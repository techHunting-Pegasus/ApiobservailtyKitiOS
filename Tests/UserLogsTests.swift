//
//  UserLogsTests.swift
//
//  Run with scripts/test-user-logs.sh (macOS, no Xcode project needed).
//

import Foundation

/// Answers uploads inside the test process. `status` and `debugEnabled` can be changed per test.
private final class FakeServer: URLProtocol {
    nonisolated(unsafe) static var status = 202
    nonisolated(unsafe) static var debugEnabled = false
    nonisolated(unsafe) static var bodies: [[String: Any]] = []
    static let lock = NSLock()

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeServer.self]
        return URLSession(configuration: configuration)
    }()

    static func reset() {
        lock.withLock { status = 202; debugEnabled = false; bodies = [] }
    }

    static var logs: [[String: Any]] {
        lock.withLock { bodies }.flatMap { $0["logs"] as? [[String: Any]] ?? [] }
    }

    static var messages: [String] { logs.compactMap { $0["message"] as? String } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let body = Self.readBody(request)
        let (status, debugEnabled) = Self.lock.withLock { () -> (Int, Bool) in
            if Self.status < 300, let body { Self.bodies.append(body) }
            return (Self.status, Self.debugEnabled)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{\"debugEnabled\": \(debugEnabled)}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    /// URLSession hands a POST body to a URLProtocol as a stream.
    private static func readBody(_ request: URLRequest) -> [String: Any]? {
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            data.append(contentsOf: buffer.prefix(count))
        }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

@main
enum UserLogsTests {

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else {
            FileHandle.standardError.write(Data("FAILED: \(message)\n".utf8))
            exit(1)
        }
    }

    /// Polls instead of a fixed sleep, so the tests are fast and not flaky.
    static func waitUntil(_ what: String, seconds: Double = 10, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            check(Date() < end, "timeout: \(what)")
            usleep(20_000)
        }
    }

    static func makeDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("user-logs-\(UUID().uuidString)")
    }

    static func main() {
        // The child process of testCrashKeepsLastPrints.
        if let path = ProcessInfo.processInfo.environment["CRASH_DIRECTORY"] {
            crashNow(in: URL(fileURLWithPath: path))
        }
        testMasker()
        testRateLimiter()
        testLineSplitter()
        testFormat()
        testStore()
        testEndpointAndDelay()
        testUpload()
        testOfflineThenOnline()
        testStop()
        testConsoleCapture()
        testCrashKeepsLastPrints()
        print("User logs tests passed")
    }

    // MARK: - Pure parts

    static func testMasker() {
        let cases = [
            ("login ok for user 7", "login ok for user 7"),
            ("token=abc123 next", "token=****** next"),
            ("https://x.com/a?access_token=abc&page=2", "https://x.com/a?access_token=******&page=2"),
            (#"{"password": "my secret 1", "name": "A"}"#, #"{"password": ******, "name": "A"}"#),
            (#"["accessToken": "abc", "id": "5"]"#, #"["accessToken": ******, "id": "5"]"#),
            ("Authorization: Basic dXNlcjpwYXNz", "Authorization: ******"),
            ("Cookie: a=1; b=2", "Cookie: ******"),
            ("sent Bearer abcdefgh12345", "sent Bearer ******"),
            ("jwt eyJhbGci.eyJzdWIi.sig-1 end", "jwt ****** end"),
            (#"{"password": "a\"b", "n": 1}"#, #"{"password": ******, "n": 1}"#),
            ("x-api-key: k1", "x-api-key: ******"),
        ]
        for (input, expected) in cases {
            let result = LogMasker.mask(input)
            check(result == expected, "mask(\(input)) = \(result)")
        }
        // The longest line, without any space, must not keep the CPU busy.
        let start = Date()
        for _ in 0..<20 { _ = LogMasker.mask(String(repeating: "a", count: UserLogs.maxMessageLength)) }
        check(Date().timeIntervalSince(start) < 1, "masking long lines is fast")
    }

    static func testRateLimiter() {
        var limiter = LogRateLimiter()
        let allowed = (0..<250).filter { _ in limiter.countLine(now: 100).isAllowed }.count
        check(allowed == 200, "200 lines per second, got \(allowed)")
        let next = limiter.countLine(now: 101)
        check(next.isAllowed && next.droppedBefore == 50, "the next second starts again and reports 50 dropped")
        check(limiter.countLine(now: 101.1).droppedBefore == 0, "dropped lines are reported once")
    }

    static func testLineSplitter() {
        var splitter = LineSplitter()
        check(splitter.append(Data("one\ntw".utf8)) == ["one"], "complete lines only")
        check(splitter.append(Data("o\n\n  \nthree\n".utf8)) == ["two", "three"], "joined pieces, no empty lines")
        let emoji = Array("नमस्ते 🎬\n".utf8)
        check(splitter.append(Data(emoji[..<4])).isEmpty, "waits for the rest")
        check(splitter.append(Data(emoji[4...])) == ["नमस्ते 🎬"], "a character split over two reads")
        let long = splitter.append(Data(repeating: 65, count: 100_000) + Data("\nnext\n".utf8))
        check(long.count == 2 && long[0].utf8.count == LineSplitter.maxLineBytes && long[1] == "next", "long lines are cut")
    }

    static func testFormat() {
        let event = UserLogFormat.event("add_to_cart", properties: ["sku": .string("A1"), "price": .int(9)])
        check(event == .init(type: .app, level: .info, message: #"add_to_cart {price: 9, sku: "A1"}"#), "custom event")
        check(UserLogFormat.event("app_open", properties: [:]) == .init(type: .system, level: .info, message: "app_open"), "automatic event")
        check(UserLogFormat.event("screen_view", properties: [:]).type == .screen, "screen")
        check(UserLogFormat.event("app_crash", properties: [:]).level == .error, "crash")
        let ok = UserLogFormat.request(method: "GET", url: "https://x.co/a", status: 200, error: nil, durationMs: 12)
        check(ok == .init(type: .api, level: .info, message: "GET https://x.co/a -> 200 (12 ms)"), "request")
        check(UserLogFormat.request(method: "GET", url: "u", status: 500, error: nil, durationMs: 1).level == .error, "HTTP 500 is an error")
        check(UserLogFormat.request(method: "GET", url: "u", status: nil, error: "offline", durationMs: 1).message.hasSuffix("no response (1 ms): offline"), "no response")
    }

    static func testEndpointAndDelay() {
        let url = UserLogUploader.endpoint(analyticsEndpoint: URL(string: "https://h.co/api/v1/analytics/events")!)
        check(url?.absoluteString == "https://h.co/api/v1/user-logs/batch", "endpoint \(String(describing: url))")
        check(UserLogUploader.delay(failures: 0) == 2 && UserLogUploader.delay(failures: 2) == 8, "backoff doubles")
        check(UserLogUploader.delay(failures: 50) == 60, "backoff is capped")
    }

    // MARK: - Disk

    static func entry(_ seq: Int, _ message: String = "line") -> UserLogEntry {
        UserLogEntry(seq: seq, at: "2026-12-24T10:00:00.000Z", type: .console, level: .info, message: message)
    }

    static func testStore() {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let guest = UserLogOwner(sessionId: "s1")
        let user = UserLogOwner(sessionId: "s1", userId: "7", email: "a@b.co")

        let store = UserLogStore(supportDirectory: directory)
        check(store.isEmpty && store.nextFile() == nil, "starts empty")
        store.append(entry(0), owner: guest)
        store.append(entry(1), owner: user)
        store.append(entry(2), owner: user)

        // A second store = the next launch after a crash: nothing was closed or flushed.
        let afterCrash = UserLogStore(supportDirectory: directory)
        let first = afterCrash.nextFile()!
        check(afterCrash.read(first)?.owner == guest, "the user change started a new file")
        afterCrash.remove(first)
        let second = afterCrash.read(afterCrash.nextFile()!)
        check(second?.owner == user && second?.entries.map(\.seq) == [1, 2], "lines survive a crash")
        afterCrash.remove(afterCrash.nextFile()!)
        check(afterCrash.isEmpty, "removed after upload")

        for seq in 0..<450 { afterCrash.append(entry(seq), owner: user) }
        check(afterCrash.read(afterCrash.nextFile()!)?.entries.count == 200, "at most 200 lines per upload")

        // Damaged files.
        let damaged = directory.appendingPathComponent("damaged.jsonl")
        try? Data("not json\n".utf8).write(to: damaged)
        check(afterCrash.read(damaged) == nil, "damaged file")
        try? (JSONEncoder().encode(user) + Data("\n".utf8) + JSONEncoder().encode(entry(1)) + Data("\n{\"seq\": 2, \"at".utf8)).write(to: damaged)
        check(afterCrash.read(damaged)?.entries.count == 1, "a cut-off last line is skipped")

        // The size limit drops the oldest lines.
        let smallDirectory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: smallDirectory) }
        let small = UserLogStore(supportDirectory: smallDirectory, maxTotalBytes: 50_000)
        for seq in 0..<2_000 { small.append(entry(seq), owner: user) }
        check((small.read(small.nextFile()!)?.entries.first?.seq ?? 0) > 0, "oldest lines dropped above the limit")
    }

    // MARK: - The whole path, with the fake server

    static func settings(directory: URL, onDebugSwitch: @escaping (Bool) -> Void = { _ in }) -> UserLogs.Settings {
        UserLogs.Settings(
            uploader: UserLogUploader(url: URL(string: "https://fake.test/api/v1/user-logs/batch")!, apiKey: "key", session: FakeServer.session),
            installId: "install-1", deviceModel: "iPhone", osVersion: "18", appVersion: "1.0",
            supportDirectory: directory, onDebugSwitch: onDebugSwitch
        )
    }

    static func testUpload() {
        FakeServer.reset()
        FakeServer.debugEnabled = true
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let switched = DispatchSemaphore(value: 0)
        let logs = UserLogs()
        logs.add(.app, .info, "before start")
        logs.start(settings(directory: directory) { if $0 { switched.signal() } })
        logs.setScreen("Home")
        logs.add(.app, .error, "password=hunter2", refId: "r1")
        for index in 0..<150 { logs.add(.console, .info, "line \(index)") }
        waitUntil("upload") { FakeServer.logs.count == 151 }

        let body = FakeServer.bodies[0], line = FakeServer.logs[0]
        check(body["installId"] as? String == "install-1" && body["appVersion"] as? String == "1.0", "batch fields")
        check(line["message"] as? String == "password=******", "masked before it leaves the device")
        check(line["screen"] as? String == "Home" && line["refId"] as? String == "r1" && line["level"] as? String == "error", "line fields")
        check(FakeServer.logs.compactMap { $0["seq"] as? Int } == Array(0..<151), "in order, no gaps")
        check(switched.wait(timeout: .now() + 5) == .success, "the dashboard's debug switch arrives")
        logs.stop()
    }

    static func testOfflineThenOnline() {
        FakeServer.reset()
        FakeServer.status = 503
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let logs = UserLogs()
        logs.start(settings(directory: directory))
        logs.add(.app, .info, "written offline")
        usleep(2_500_000) // One failed upload.
        check(FakeServer.logs.isEmpty, "server was down")
        logs.stop()
        logs.waitUntilIdle()

        FakeServer.lock.withLock { FakeServer.status = 202 }
        let nextLaunch = UserLogs()
        nextLaunch.start(settings(directory: directory))
        waitUntil("the next launch sends it") { FakeServer.messages == ["written offline"] }
        nextLaunch.stop()
    }

    static func testStop() {
        FakeServer.reset()
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let logs = UserLogs()
        logs.start(settings(directory: directory))
        logs.stop()
        logs.add(.app, .info, "while off")
        usleep(2_500_000)
        check(FakeServer.logs.isEmpty, "nothing is collected or sent while off")
        logs.start(settings(directory: directory))
        logs.add(.app, .info, "on again")
        waitUntil("works after a restart") { FakeServer.messages == ["on again"] }
        logs.stop()
    }

    // MARK: - Console

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        var all: [String] { lock.withLock { lines } }
    }

    static func testConsoleCapture() {
        // Stands in for Xcode's console, to check that prints still arrive there.
        let consoleFile = FileManager.default.temporaryDirectory.appendingPathComponent("console-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: consoleFile.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: consoleFile) }
        fflush(stdout)
        let realStdout = dup(STDOUT_FILENO)
        let consoleHandle = open(consoleFile.path, O_WRONLY | O_APPEND)
        dup2(consoleHandle, STDOUT_FILENO)

        let lines = Lines()
        ConsoleCapture.shared.start { lines.add($0) }
        print("from print")
        NSLog("from NSLog")
        APIObservabilityLogger.write("from the SDK")
        waitUntil("print and NSLog") { lines.all.contains("from print") && lines.all.contains { $0.hasSuffix("from NSLog") } }

        // More than a pipe holds: print must wait for the reader, not lose lines or hang.
        for index in 0..<20_000 { print("burst \(index)") }
        waitUntil("20,000 lines") { lines.all.last == "burst 19999" }
        check(lines.all.filter { $0.hasPrefix("burst") }.count == 20_000, "no line lost")
        check(!lines.all.contains("from the SDK"), "the SDK's own messages are not captured")

        ConsoleCapture.shared.stop()
        print("after stop")
        fflush(stdout)
        usleep(200_000)
        check(!lines.all.contains("after stop"), "stop ends the capture")

        ConsoleCapture.shared.start { lines.add($0) }
        print("second start")
        waitUntil("restart") { lines.all.contains("second start") }
        ConsoleCapture.shared.stop()

        dup2(realStdout, STDOUT_FILENO)
        close(realStdout)
        close(consoleHandle)
        let console = (try? String(contentsOf: consoleFile, encoding: .utf8)) ?? ""
        for expected in ["from print", "from the SDK", "burst 19999", "after stop", "second start"] {
            check(console.contains(expected + "\n"), "the real console still shows \"\(expected)\"")
        }
    }

    /// Runs this executable again as a child that prints and crashes, then reads what it left on disk.
    static func testCrashKeepsLastPrints() {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.environment = ProcessInfo.processInfo.environment.merging(["CRASH_DIRECTORY": directory.path]) { $1 }
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try? child.run()
        child.waitUntilExit()
        check(child.terminationReason == .uncaughtSignal, "the child crashed")

        let store = UserLogStore(supportDirectory: directory)
        let saved = store.nextFile().flatMap(store.read)?.entries.map(\.message) ?? []
        check(saved.contains("last words"), "the last print before a crash is kept, got \(saved)")
    }

    static func crashNow(in directory: URL) -> Never {
        AnalyticsCrashReporter.install(markerURL: AnalyticsCrashReporter.markerURL(in: directory))
        FakeServer.status = 503
        UserLogs.shared.start(settings(directory: directory))
        ConsoleCapture.shared.start { UserLogs.shared.add(.console, .info, $0) }
        print("last words")
        abort()
    }
}
