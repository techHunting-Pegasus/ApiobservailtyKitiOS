//
//  TransparencyTests.swift
//
//  "The app must not notice the SDK": the same requests run once without and once
//  with the SDK, and scripts/test-transparency.sh compares what the app got.
//  Lines starting with "APP " are compared. The second run also checks the logs.
//

import CryptoKit
import Foundation

/// An app's session delegate that answers certificates in the session-wide method.
class CertificateDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    var acceptsCertificate = true
    var certificateCalls = 0
    var wasOnMainThread = true

    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        certificateCalls += 1
        wasOnMainThread = wasOnMainThread && Thread.isMainThread
        guard acceptsCertificate, let trust = challenge.protectionSpace.serverTrust else {
            return completionHandler(.cancelAuthenticationChallenge, nil)
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

/// An app's session delegate that answers logins and redirects.
final class LoginDelegate: CertificateDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    var password = "p"
    var followsRedirects = true
    var loginCalls = 0
    var redirectCalls = 0
    /// The path of the app's own task: apps look their request up by it.
    var taskPath: String?

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        loginCalls += 1
        taskPath = task.originalRequest?.url?.path
        guard challenge.previousFailureCount == 0 else { return completionHandler(.performDefaultHandling, nil) }
        completionHandler(.useCredential, URLCredential(user: "u", password: password, persistence: .none))
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        redirectCalls += 1
        completionHandler(followsRedirects ? request : nil)
    }
}

struct Answer {
    var status = "none"
    var json: [String: Any] = [:]
}

@main
enum TransparencyTests {

    static let usesSDK = CommandLine.arguments[1] == "sdk"
    static let root = CommandLine.arguments[2]
    static let secureRoot = CommandLine.arguments[3]

    static func main() async {
        setvbuf(stdout, nil, _IONBF, 0)
        HTTPCookieStorage.shared.removeCookies(since: .distantPast)
        URLCache.shared.removeAllCachedResponses()
        if usesSDK {
            APIObservabilityStore.shared.removeAll()
            // Port 9: the SDK's own server is down, so every log stays in the store.
            APIObservability.shared.start(configuration: .init(
                interval: 3600, batchSize: 1_000, monitoringURL: URL(string: "http://127.0.0.1:9/logs"), logToConsole: false
            ))
        }
        await testCookies()
        await testLogins()
        await testCertificates()
        await testRedirects()
        await testBodies()
        await testCache()
        await testConnections()
        await testTimeoutAndCancel()
        await testManySessions()
        if usesSDK { checkLogs() }
    }

    // MARK: - Helpers

    static func app(_ name: String, _ value: Any) { print("APP \(name): \(value)") }

    static func check(_ condition: Bool, _ message: String) {
        guard condition else {
            print("FAIL: \(message)")
            exit(1)
        }
    }

    /// How an app creates its session, through the SDK's helper when the SDK runs.
    static func makeSession(
        _ configuration: URLSessionConfiguration, delegate: URLSessionDelegate? = nil, queue: OperationQueue? = nil
    ) -> URLSession {
        let configuration = usesSDK
            ? APIObservability.shared.configureURLSessionConfiguration(configuration, delegate: delegate, delegateQueue: queue)
            : configuration
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
    }

    static func call(
        _ session: URLSession, _ url: String, body: Data? = nil, delegate: URLSessionTaskDelegate? = nil, timeout: TimeInterval = 8
    ) async -> Answer {
        var request = URLRequest(url: URL(string: url)!, timeoutInterval: timeout)
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
        }
        do {
            let (data, response) = try await session.data(for: request, delegate: delegate)
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            return Answer(status: "HTTP \((response as! HTTPURLResponse).statusCode)", json: json ?? [:])
        } catch {
            return Answer(status: "error \((error as NSError).code)")
        }
    }

    static func bytes(_ count: Int) -> Data { Data((0..<count).map { UInt8(65 + $0 % 26) }) }

    static func isIntact(_ body: Data, _ answer: Answer) -> Bool {
        answer.json["md5"] as? String == Insecure.MD5.hash(data: body).map { String(format: "%02x", $0) }.joined()
    }

    static func hits(_ path: String) async -> Any {
        await call(.shared, "\(root)/hits?path=\(path)").json["count"] ?? "none"
    }

    // MARK: - The same requests without and with the SDK

    static func testCookies() async {
        _ = await call(.shared, root + "/set-cookie?name=shared")
        app("shared session sends its cookie", await call(.shared, root + "/echo").json["cookie"] ?? "none")

        let privateSession = makeSession(.ephemeral)
        _ = await call(privateSession, root + "/set-cookie?name=private")
        app("private session sends its cookie", await call(privateSession, root + "/echo").json["cookie"] ?? "none")
        app("cookies in the app's shared storage", (HTTPCookieStorage.shared.cookies ?? []).map(\.name).sorted())

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = ["X-App": "yes"]
        let headers = await call(makeSession(configuration), root + "/echo").json
        app("session header reaches the server", headers["app"] ?? "none")
        app("SDK's hidden header reaches the server", headers["sdk"] ?? "no")
    }

    static func testLogins() async {
        let login = LoginDelegate()
        let answer = await call(makeSession(.ephemeral, delegate: login), root + "/basic?a")
        app("login", "\(answer.status), asked \(login.loginCalls)x, session-wide \(login.certificateCalls)x, task \(login.taskPath ?? "none")")

        let wrong = LoginDelegate()
        wrong.password = "wrong"
        app("wrong login", "\(await call(makeSession(.ephemeral, delegate: wrong), root + "/basic?b").status), asked \(wrong.loginCalls)x")

        let body = bytes(200_000)
        let post = await call(makeSession(.ephemeral, delegate: LoginDelegate()), root + "/basic?c", body: body)
        app("POST with login", "\(post.status), body intact \(isIntact(body, post))")

        let perRequest = LoginDelegate()
        let session = makeSession(.ephemeral)
        app("login delegate of one request", "\(await call(session, root + "/basic?d", delegate: perRequest).status), asked \(perRequest.loginCalls)x")
        app("login without delegate", await call(makeSession(.ephemeral), root + "/basic?e").status)
    }

    static func testCertificates() async {
        let accepting: [(String, CertificateDelegate)] = [
            ("session-wide", CertificateDelegate()), ("with login method too", LoginDelegate()),
        ]
        for (name, delegate) in accepting {
            let accepted = await call(makeSession(.ephemeral, delegate: delegate), secureRoot + "/echo")
            app("own certificate, \(name)", "\(accepted.status), asked \(delegate.certificateCalls)x")
        }
        let refusing = CertificateDelegate()
        refusing.acceptsCertificate = false
        app("refused certificate", "\(await call(makeSession(.ephemeral, delegate: refusing), secureRoot + "/echo").status), asked \(refusing.certificateCalls)x")
        app("unknown certificate without delegate", await call(makeSession(.ephemeral), secureRoot + "/echo").status)

        let onMain = CertificateDelegate()
        _ = await call(makeSession(.ephemeral, delegate: onMain, queue: .main), secureRoot + "/echo")
        app("delegate is called on the app's queue", onMain.wasOnMainThread && onMain.certificateCalls == 1)
    }

    static func testRedirects() async {
        for follows in [true, false] {
            let delegate = LoginDelegate()
            delegate.followsRedirects = follows
            let answer = await call(makeSession(.ephemeral, delegate: delegate), root + "/redirect302?\(follows)")
            app("redirect, app follows \(follows)", "\(answer.status) \(answer.json["method"] ?? ""), asked \(delegate.redirectCalls)x")
        }
        let perRequest = LoginDelegate()
        perRequest.followsRedirects = false
        app("redirect, delegate of one request", "\(await call(.shared, root + "/redirect302?one", delegate: perRequest).status), asked \(perRequest.redirectCalls)x")
        app("redirect without delegate", await call(.shared, root + "/redirect302?none").status)
    }

    static func testBodies() async {
        for count in [10, 300_000, 6_000_000] {
            let body = bytes(count)
            let plain = await call(.shared, root + "/echo", body: body)
            app("POST \(count) bytes", "\(plain.status), body intact \(isIntact(body, plain))")
            let redirected = await call(.shared, root + "/redirect307?\(count)", body: body)
            app("POST \(count) bytes, redirect 307", "\(redirected.status) \(redirected.json["method"] ?? ""), body intact \(isIntact(body, redirected))")
        }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
        app("body copies left on disk", files.filter { $0.hasPrefix("api-observability-body") }.count)
    }

    static func testCache() async {
        for control in ["max-age=600", "no-store", "no-cache", "none"] {
            let path = "/cached/\(control)"
            for _ in 0..<3 {
                _ = await call(.shared, root + path)
                try? await Task.sleep(nanoseconds: 300_000_000) // iOS stores the answer a moment later.
            }
            app("downloads for 3 requests, Cache-Control \(control)", await hits(path))
            let stored = URLCache.shared.cachedResponse(for: URLRequest(url: URL(string: root + path)!)) != nil
            app("answer is stored, Cache-Control \(control)", stored)
        }
        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = makeSession(configuration)
        for _ in 0..<3 { _ = await call(session, root + "/cached/max-age=600?ignore") }
        app("downloads for 3 requests, app ignores the cache", await hits("/cached/max-age=600?ignore"))
    }

    static func testConnections() async {
        let before = await call(.shared, root + "/connections").json["count"] as? Int ?? 0
        for _ in 0..<30 { _ = await call(.shared, root + "/echo") }
        let after = await call(.shared, root + "/connections").json["count"] as? Int ?? 1_000
        app("30 requests reuse connections", after - before <= 2)
    }

    static func testTimeoutAndCancel() async {
        app("request timeout", await call(.shared, root + "/slow?request", timeout: 1).status)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 1
        let session = makeSession(configuration)
        // Without its own timeout, the request uses the session's.
        let error = await withCheckedContinuation { continuation in
            session.dataTask(with: URL(string: root + "/slow?session")!) { _, _, error in
                continuation.resume(returning: (error as NSError?)?.code ?? 0)
            }.resume()
        }
        app("session timeout", error)

        let task = Task { await call(.shared, root + "/slow?cancelled") }
        try? await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        app("cancelled request", await task.value.status)
    }

    /// More sessions than the SDK keeps: old ones must still work, new ones must not pile up.
    static func testManySessions() async {
        let first = makeSession(.ephemeral)
        var statuses = Set<String>()
        for _ in 0..<60 { statuses.insert(await call(makeSession(.ephemeral), root + "/echo").status) }
        statuses.insert(await call(first, root + "/echo").status)
        app("60 sessions, then the first one again", statuses.sorted())
    }

    // MARK: - Logs (only with the SDK)

    static func checkLogs() {
        APIObservabilityURLProtocol.logQueue.sync {}
        let logs = APIObservabilityStore.shared.pendingLogs(limit: 1_000)
        func log(_ part: String) -> APIRequestLog? {
            let found = logs.filter { $0.url.contains(part) }
            check(found.count == 1, "\(part): \(found.count) logs instead of 1")
            return found.first
        }
        check(log("/slow?request")?.error?.hasSuffix("[NSURLErrorDomain -1001]") == true, "A request timeout is not logged as a timeout")
        check(log("/slow?session")?.error?.hasSuffix("[NSURLErrorDomain -1001]") == true, "A session timeout is not logged as a timeout")
        check(log("/slow?cancelled")?.error?.hasSuffix("[NSURLErrorDomain -999]") == true, "A cancel is not logged as a cancel")
        check(log("/redirect302?false")?.responseStatus == 302, "A refused redirect has the wrong status")
        check(log("/redirect302?true")?.responseStatus == 200, "A followed redirect has the wrong status")
        check(log("/basic?a")?.responseStatus == 200, "A login has the wrong status")
        let post = log("/redirect307?300000")
        check(post?.responseStatus == 200 && post?.requestBody?.count == 300_000, "A redirected POST lost its status or body")
        check(logs.allSatisfy { $0.requestHeaders?[ForwardingSessionPool.idHeader] == nil }, "The hidden header is in the logs")
        print("ok: \(logs.count) logs")
    }
}
