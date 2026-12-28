//
//  HostSafetyTests.swift
//
//  "The SDK must never crash the app": bad answers, cancelled requests, a dead
//  server and unreadable files. A crash ends the process, so finishing is passing.
//  Run with scripts/test-host-safety.sh (macOS, no Xcode project needed).
//

import Foundation

@main
enum HostSafetyTests {

    static let normalKinds = ["ok", "empty", "html", "slow", "hang-up", "cut-off", "error500", "error401", "error429"]
    static let badKinds = ["garbage", "cut-json", "null", "huge-number", "deep", "too-deep", "same-keys", "ok"]

    static func main() {
        let root = CommandLine.arguments[1]
        let tests = CommandLine.arguments.dropFirst(2)
        setvbuf(stdout, nil, _IONBF, 0)
        if tests.contains("network") {
            testNetworkTypeFromManyThreads()
        }
        if tests.contains("cancel") {
            // Nothing listens on port 9: the SDK's own server is down.
            testRequests(normalKinds, root: root, monitoringURL: "http://127.0.0.1:9/monitor", count: 6_000)
        }
        if tests.contains("answers") {
            // The SDK's own server answers with garbage too.
            testRequests(badKinds, root: root, monitoringURL: root + "/garbage", count: 1_000)
        }
        if tests.contains("bodies") { testBadBodies() }
        if tests.contains("logs") { testUnreadableLogFile() }
        print("PASS: \(tests.joined(separator: ", "))")
    }

    /// Read by every finished request while the system reports a network change.
    static func testNetworkTypeFromManyThreads() {
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for _ in 0..<20_000 { _ = APINetworkInfo.shared.networkType }
        }
        Thread.sleep(forTimeInterval: 0.5)
        print("ok: network type")
    }

    /// Many requests at once; every second one is cancelled close to the moment it ends.
    static func testRequests(_ kinds: [String], root: String, monitoringURL: String, count: Int) {
        let sdk = APIObservability.shared
        sdk.start(configuration: .init(
            interval: 1, batchSize: 5, monitoringURL: URL(string: monitoringURL), logToConsole: false
        ))
        let configuration = sdk.configureURLSessionConfiguration(.ephemeral)
        configuration.httpMaximumConnectionsPerHost = 16
        configuration.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: configuration)

        let group = DispatchGroup()
        let limit = DispatchSemaphore(value: 32)
        for index in 0..<count {
            limit.wait()
            group.enter()
            var request = URLRequest(url: URL(string: "\(root)/\(kinds[index % kinds.count])/\(index)")!)
            if index % 3 == 0 {
                request.httpMethod = "POST"
                request.httpBody = Data(#"{"password": "secret", "index": \#(index)}"#.utf8)
            }
            let task = session.dataTask(with: request) { _, _, _ in
                limit.signal()
                group.leave()
            }
            task.resume()
            if index % 2 == 0 {
                let delay = Double.random(in: 0...0.02)
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) { task.cancel() }
            }
        }
        guard group.wait(timeout: .now() + 120) == .success else { fatalError("Some requests never finished") }
        sdk.stop()
        session.invalidateAndCancel()
        print("ok: \(count) requests, SDK server \(monitoringURL)")
    }

    /// Bodies the request log reads, on a small stack like a background thread has.
    static func testBadBodies() {
        let bodies: [(String, String)] = [
            ("huge number", #"{"value": 1e999}"#),
            ("huge negative number", #"[-1e999]"#),
            ("nested 500 levels", String(repeating: "[", count: 500) + String(repeating: "]", count: 500)),
            ("nested objects", String(repeating: #"{"a":"#, count: 500) + "1" + String(repeating: "}", count: 500)),
            ("lone surrogate", #"{"a": "\ud800"}"#),
            ("form without values", "=&=&a"),
            ("only separators", "&&&&"),
        ]
        for (name, body) in bodies {
            print("body: \(name)")
            let done = DispatchSemaphore(value: 0)
            let thread = Thread {
                _ = APILogSanitizer.sanitizeBody(Data(body.utf8), sensitiveKeys: ["password"], maxSize: 1_000_000)
                done.signal()
            }
            thread.stackSize = 512 * 1024 // Secondary threads on iOS have 512 KB.
            thread.start()
            done.wait()
        }
        // Brackets inside a text are not levels: such a body is still logged and masked.
        let brackets = #"{"text": "\""# + String(repeating: "[", count: 200) + #"", "password": "secret"}"#
        let logged = APILogSanitizer.sanitizeBody(Data(brackets.utf8), sensitiveKeys: ["password"], maxSize: 1_000_000)
        guard logged?.contains("[[[") == true, logged?.contains("secret") == false else {
            fatalError("A normal body with brackets was not logged correctly")
        }
        print("ok: bad bodies")
    }

    /// A damaged log file that can be neither read nor deleted.
    static func testUnreadableLogFile() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("host-safety-\(UUID().uuidString)")
        let logs = folder.appendingPathComponent("user-logs")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try? Data("damaged".utf8).write(to: logs.appendingPathComponent("0-1.jsonl"))
        chmod(logs.path, 0o500) // Read-only folder: deleting a file in it fails.
        defer {
            chmod(logs.path, 0o700)
            try? FileManager.default.removeItem(at: folder)
        }

        let userLogs = UserLogs()
        userLogs.start(UserLogs.Settings(
            uploader: UserLogUploader(url: URL(string: "http://127.0.0.1:9/logs")!, apiKey: "test"),
            installId: "test", deviceModel: "test", osVersion: "test", appVersion: "test",
            supportDirectory: folder, onDebugSwitch: { _ in }
        ))
        Thread.sleep(forTimeInterval: 3) // The first upload starts after 2 s.
        let answered = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { userLogs.waitUntilIdle(); answered.signal() }
        guard answered.wait(timeout: .now() + 10) == .success else { fatalError("The log queue is stuck") }
        userLogs.stop()
        print("ok: unreadable log file")
    }
}
