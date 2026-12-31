import Foundation
import CryptoKit

/// Usage: netlab <none|sdk> <http root> <https root> <case...>. Results go to stderr as "R|case|value".
final class AppDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    var challenges = 0, redirects = 0
    var allowsRedirect = true, acceptsCertificate = true
    func urlSession(_ s: URLSession, task: URLSessionTask, didReceive c: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        challenges += 1
        if let trust = c.protectionSpace.serverTrust {
            acceptsCertificate ? completionHandler(.useCredential, URLCredential(trust: trust)) : completionHandler(.cancelAuthenticationChallenge, nil)
        } else if c.previousFailureCount > 0 { completionHandler(.performDefaultHandling, nil)
        } else { completionHandler(.useCredential, URLCredential(user: "u", password: "p", persistence: .none)) }
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        redirects += 1; completionHandler(allowsRedirect ? newRequest : nil)
    }
}

@main enum NetLab {
    static let mode = CommandLine.arguments[1], root = CommandLine.arguments[2], secure = CommandLine.arguments[3]
    static let captures = mode != "none"
    static func report(_ name: String, _ value: Any) { FileHandle.standardError.write(Data("R|\(name)|\(value)\n".utf8)) }

    static func call(_ session: URLSession = .shared, _ url: String, body: Data? = nil, stream: Bool = false, headers: [String: String] = [:],
                     timeout: Double = 5) async -> (status: String, json: [String: Any], data: Data) {
        var r = URLRequest(url: URL(string: url)!); r.timeoutInterval = timeout
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        if let body { r.httpMethod = "POST"; if stream { r.httpBodyStream = InputStream(data: body) } else { r.httpBody = body } }
        do {
            let (d, resp) = try await session.data(for: r)
            return ("HTTP \((resp as! HTTPURLResponse).statusCode)", (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:], d)
        } catch { return ("error \((error as NSError).code)", [:], Data()) }
    }
    /// How an app makes its own session, with the SDK's helper when the SDK runs.
    static func session(_ c: URLSessionConfiguration, _ d: AppDelegate? = nil) -> URLSession {
        guard captures else { return URLSession(configuration: c, delegate: d, delegateQueue: nil) }
        #if TRIAL
        let direct = ProcessInfo.processInfo.environment["CHALLENGE"] == "direct"
        return URLSession(configuration: APIObservability.shared.configureURLSessionConfiguration(c, delegate: direct ? d : nil), delegate: d, delegateQueue: nil)
        #else
        return URLSession(configuration: APIObservability.shared.configureURLSessionConfiguration(c), delegate: d, delegateQueue: nil)
        #endif
    }
    static func logs(_ part: String) async -> [APIRequestLog] {
        try? await Task.sleep(nanoseconds: 600_000_000)
        return APIObservabilityStore.shared.pendingLogs(limit: 500).filter { $0.url.contains(part) }
    }
    static func short(_ l: APIRequestLog) -> String { "\(l.method) \(l.url.split(separator: "/").last!) status=\(l.responseStatus.map(String.init) ?? "nil") error=\(l.error ?? "nil")" }
    static func tempFiles() -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []).filter { $0.hasPrefix("api-observability-body") }.count
    }
    static func md5(_ d: Data) -> String { Insecure.MD5.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    static func main() async {
        if captures {
            APIObservabilityStore.shared.removeAll()
            APIObservability.shared.start(configuration: .init(
                maxBodySize: Int(ProcessInfo.processInfo.environment["MAX_BODY"] ?? "") ?? 1_000_000,
                monitoringURL: URL(string: "http://127.0.0.1:9/x"), apikey: "k",
                logToConsole: ProcessInfo.processInfo.environment["CONSOLE"] != "0"))
        }
        for name in CommandLine.arguments.dropFirst(4) { await run(name) }
    }

    static func run(_ name: String) async {
        switch name {
        case "cookies":
            _ = await call(.shared, root + "/set-cookie?n=shared")
            report("1 shared session: cookie sent back", await call(.shared, root + "/echo").json["cookie"] ?? "none")
            report("1 app sets Cookie header itself", await call(.shared, root + "/echo", headers: ["Cookie": "mine=1"]).json["cookie"] ?? "none")
            let own = session(.ephemeral)
            _ = await call(own, root + "/set-cookie?n=private")
            report("1 private (ephemeral) session: cookie sent back", await call(own, root + "/echo").json["cookie"] ?? "none")
            report("1 cookies now in the app's shared storage", (HTTPCookieStorage.shared.cookies ?? []).map(\.name).sorted())
            let c = URLSessionConfiguration.default; c.httpAdditionalHeaders = ["X-App": "yes"]
            let e = await call(session(c), root + "/echo")
            report("1 session header reaches server / SDK's id header leaks", "\(e.json["x"] ?? "none") / \(e.json["sdk"] ?? "no")")
        case "login":
            let d = AppDelegate()
            let a = await call(session(.ephemeral, d), root + "/basic?r=a")
            report("2 Basic login, app has handler", "\(a.status), handler called \(d.challenges)x")
            let d2 = AppDelegate(), body = Data(repeating: 65, count: 200_000)
            let b = await call(session(.ephemeral, d2), root + "/basic?r=b", body: body)
            report("14 POST + 401 login", "\(b.status), handler \(d2.challenges)x, body intact \(b.json["md5"] as? String == md5(body))")
            report("2 Basic login, no handler (URLSession.shared)", await call(.shared, root + "/basic?r=c").status)
        case "certificate":
            let d = AppDelegate()
            let a = await call(session(.ephemeral, d), secure + "/echo"); report("2 own certificate, app accepts it", "\(a.status), handler called \(d.challenges)x")
            let d2 = AppDelegate(); d2.acceptsCertificate = false
            let b = await call(session(.ephemeral, d2), secure + "/echo"); report("2 app refuses the certificate (pinning)", "\(b.status), handler called \(d2.challenges)x")
            report("2 bad certificate, no handler", await call(.shared, secure + "/echo").status)
            if captures { for l in await logs(":" + secure.split(separator: ":").last!) { report("10 log text", short(l)) } }
        case "disk":
            let body = Data(repeating: 66, count: 6_000_000)
            let r = await call(.shared, root + "/echo", body: body, stream: true, timeout: 20)
            report("3 POST 6 MB, writes above 1 MB fail", "\(r.status), body intact \(r.json["md5"] as? String == md5(body))")
        case "tempfiles":
            let body = Data(repeating: 67, count: 6_000_000)
            async let r = call(.shared, root + "/slow?t=1", body: body)
            try? await Task.sleep(nanoseconds: 500_000_000)
            report("3 body copies on disk while uploading", tempFiles())
            _ = await r; try? await Task.sleep(nanoseconds: 200_000_000)
            report("3 body copies on disk after success", tempFiles())
            let t = Task { await call(.shared, root + "/slow?t=1", body: body) }
            try? await Task.sleep(nanoseconds: 300_000_000); t.cancel(); _ = await t.value; try? await Task.sleep(nanoseconds: 300_000_000)
            report("3 body copies on disk after cancel", tempFiles())
        case "hold": // Killed from outside while uploading.
            _ = await call(.shared, root + "/slow?t=9", body: Data(repeating: 67, count: 6_000_000), timeout: 20)
        case "leftover": report("3 body copies on disk after the app was killed", tempFiles())
        case "delay":
            for (n, label) in [(1000, "48 KB"), (15_500, "950 KB")] {
                var times: [Double] = []
                var size = 0
                for i in 0..<16 {
                    let s = DispatchTime.now().uptimeNanoseconds
                    let r = await call(.shared, root + "/big?n=\(n)&i=\(i)", timeout: 30); size = r.data.count
                    times.append(Double(DispatchTime.now().uptimeNanoseconds - s) / 1e6)
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                report("5 total time, median of 15, \(label) (\(size / 1000) KB)", String(format: "%.1f ms", times.dropFirst().sorted()[7]))
            }
        case "connections":
            let before = await call(.shared, root + "/connections").json["n"] as! Int
            let s = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<50 { _ = await call(.shared, root + "/echo") }
            let ms = Double(DispatchTime.now().uptimeNanoseconds - s) / 1e6
            report("6 new connections for 50 requests", "\((await call(.shared, root + "/connections").json["n"] as! Int) - before)  (\(Int(ms)) ms)")
            let p = DispatchTime.now().uptimeNanoseconds
            await withTaskGroup(of: Void.self) { g in for i in 0..<20 { g.addTask { _ = await call(.shared, root + "/slow?t=0.3&i=\(i)", timeout: 20) } } }
            report("6 20 parallel requests of 300 ms", "\((DispatchTime.now().uptimeNanoseconds - p) / 1_000_000) ms")
        case "redirect":
            let d = AppDelegate(); d.allowsRedirect = false
            let a = await call(session(.ephemeral, d), root + "/r302?refuse"); report("9 app refuses redirect", "\(a.status), app asked \(d.redirects)x")
            let d2 = AppDelegate()
            let b = await call(session(.ephemeral, d2), root + "/r302?accept"); report("9 app accepts redirect", "\(b.status) \(b.json["method"] ?? ""), app asked \(d2.redirects)x")
            if captures {
                let l = (await logs("r302")) + (await logs("/echo"))
                for x in l { report("9 log", short(x)) }
                report("9 logs / different request IDs", "\(l.count) / \(Set(l.map(\.requestId)).count)")
            }
        case "post307":
            for (label, count) in [("300 KB", 300_000), ("6 MB", 6_000_000)] {
                let body = Data((0..<count).map { UInt8(65 + $0 % 26) })
                let r = await call(.shared, root + "/r307?\(count)", body: body, timeout: 8)
                report("14 POST \(label) + 307", "\(r.status) \(r.json["method"] ?? ""), body intact \(r.json["md5"] as? String == md5(body))")
            }
            let d = AppDelegate(); d.allowsRedirect = false
            report("14 POST + 307, app refuses", await call(session(.ephemeral, d), root + "/r307?no", body: Data(repeating: 65, count: 300_000), timeout: 8).status)
            if captures { for x in (await logs("r307")) + (await logs("/echo")) { report("14 log", short(x) + " body=\(x.requestBody?.count ?? 0)") } }
            let t = AppDelegate(); t.allowsRedirect = false
            var tr = URLRequest(url: URL(string: root + "/r302?task")!); tr.timeoutInterval = 5
            let ta = try? await URLSession.shared.data(for: tr, delegate: t)
            report("9 delegate given per request, refuses", "HTTP \((ta?.1 as? HTTPURLResponse)?.statusCode ?? 0), asked \(t.redirects)x")
            report("14 body copies left on disk", tempFiles())
        case "cache":
            for _ in 0..<3 { _ = await call(.shared, root + "/cached?a"); try? await Task.sleep(nanoseconds: 300_000_000) }
            report("15 server downloads for 3 requests, cache allowed", await call(.shared, root + "/hits?p=/cached?a").json["n"]!)
            let c = URLSessionConfiguration.default; c.requestCachePolicy = .reloadIgnoringLocalCacheData
            let s = session(c)
            for _ in 0..<3 { _ = await call(s, root + "/cached?b"); try? await Task.sleep(nanoseconds: 300_000_000) }
            report("15 same, but app said: never use the cache", await call(.shared, root + "/hits?p=/cached?b").json["n"]!)
            if captures { report("15 logs for the 3 cached requests", (await logs("/cached?a")).count) }
        case "misc":
            _ = await call(.shared, root + "/echo?access_token=SECRET123&q=1")
            let l = (await logs("SECRET123")); report("11 URL in API log", l.first.map { $0.url.split(separator: "/").last! } ?? "none")
            report("11 same URL in Realtime/Saved logs", LogMasker.mask("GET /echo?access_token=SECRET123&q=1"))
            let t = Task { await call(.shared, root + "/slow?t=3") }
            try? await Task.sleep(nanoseconds: 300_000_000); t.cancel(); _ = await t.value
            for x in await logs("/slow") { report("17 cancelled request in log", short(x)) }
            _ = await call(.shared, "http://127.0.0.1:1/dead"); for x in await logs("/dead") { report("10 log text", short(x)) }
        case "timeout":
            for i in 0..<4 { _ = await call(.shared, root + "/slow?t=4&r=\(i)", timeout: 1) }
            let c = URLSessionConfiguration.default; c.timeoutIntervalForRequest = 1
            let s = session(c)
            for i in 0..<4 { _ = try? await s.data(from: URL(string: root + "/slow?t=4&s=\(i)")!) }
            let t = Task { await call(.shared, root + "/slow?t=3&cancel") }
            try? await Task.sleep(nanoseconds: 300_000_000); t.cancel(); _ = await t.value
            for x in await logs("/slow") { report("17 log", short(x)) }
        case "fullbody":
            for n in [20_000, 60_000, 120_000] {
                let r = await call(.shared, root + "/big?n=\(n)", timeout: 30)
                let l = await logs("/big?n=\(n)")
                report("3 answer of \(r.data.count / 1000) KB, maxBodySize \(ProcessInfo.processInfo.environment["MAX_BODY"] ?? "default")",
                       l.first.map { "log saved, body \($0.responseBody.map { $0.count < 60 ? $0 : "\($0.count / 1000) KB" } ?? "nil")" } ?? "WHOLE LOG MISSING")
            }
        default: report("unknown", name)
        }
    }
}
