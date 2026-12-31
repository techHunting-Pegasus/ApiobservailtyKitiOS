"""Applies the trial fixes to a copy of the SDK (argument: SDK source folder)."""
import re, sys, pathlib
root = pathlib.Path(sys.argv[1])

def edit(path, pairs):
    p = root / path; s = p.read_text()
    for old, new in pairs:
        assert s.count(old) == 1, (path, s.count(old), old[:70])
        s = s.replace(old, new)
    p.write_text(s)

P = "Networking/APIObservabilityURLProtocol.swift"
s = (root / P).read_text()

# --- one shared forwarding session instead of one per request (1, 6, 15)
start = s.index("        let sessionConfiguration = URLSessionConfiguration.ephemeral")
end = s.index("    private func prepareRequestBody")
s = s[:start] + '''        let sessionId = mutableRequest.value(forHTTPHeaderField: ForwardingSession.idHeader)
        mutableRequest.setValue(nil, forHTTPHeaderField: ForwardingSession.idHeader)
        let forwarding = ForwardingSession.find(sessionId)
        appDelegate = forwarding.appDelegate
        let task = forwarding.start(mutableRequest as URLRequest, for: self)
        stateLock.withLock { forwardedTask = task }
        task.resume()
    }

    override func stopLoading() {
        let task = stateLock.withLock { () -> URLSessionTask? in
            isStopped = true
            return forwardedTask
        }
        task?.cancel()
        if !handedOverBody { removeForwardedBodyFile() }
    }

    private var stopped: Bool { stateLock.withLock { isStopped } }

''' + s[end:]
s = s.replace("    private var session: URLSession? // Guarded by stateLock.\n", '''    private var forwardedTask: URLSessionTask? // Guarded by stateLock.
    private var isStopped = false // Guarded by stateLock.
    private var handedOverBody = false
    private var isLogged = false
    private var addedRequestId = false
    private weak var appDelegate: URLSessionDelegate?
    private var challengeSender: ChallengeSender?
    static let bodyFileKey = "APIObservabilityBodyFile"
    static let logQueue = DispatchQueue(label: "com.apiobservability.log-builder", qos: .utility)
''')
s = s.replace("            mutableRequest.setValue(\n                requestId,", "            addedRequestId = true\n            mutableRequest.setValue(\n                requestId,")

# --- body: reuse after a redirect (14), memory when the disk is full (3)
s = s.replace("        guard let stream = request.httpBodyStream else { return }\n", '''        if let path = URLProtocol.property(forKey: Self.bodyFileKey, in: request) as? String {
            let fileURL = URL(fileURLWithPath: path)
            stateLock.withLock { forwardedBodyFileURL = fileURL }
            let body = (try? Data(contentsOf: fileURL, options: .alwaysMapped)) ?? Data()
            requestBodyTruncated = body.count > configuration.maxBodySize
            requestBodyData = Data(body.prefix(configuration.maxBodySize))
            forwardedRequest.httpBodyStream = InputStream(url: fileURL)
            return
        }
        guard let stream = request.httpBodyStream else { return }
''')
a = s.index("        guard FileManager.default.createFile("); b = s.index("        forwardedRequest.httpBodyStream = InputStream(url: fileURL)\n    }")
s = s[:a] + '''        FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let output = OutputStream(url: fileURL, append: false)
        stream.open()
        output?.open()
        defer {
            stream.close()
            output?.close()
        }
        requestBodyData = Data()
        var memoryBody: Data? // Set only when the disk refuses the copy.
        var copied = 0
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { throw stream.streamError ?? CocoaError(.fileReadUnknown) }
            if count == 0 { break }
            let remaining = max(0, configuration.maxBodySize - (requestBodyData?.count ?? 0))
            requestBodyTruncated = requestBodyTruncated || count > remaining
            requestBodyData?.append(contentsOf: buffer.prefix(min(count, remaining)))
            if memoryBody == nil {
                var written = 0
                while written < count {
                    let size = buffer.withUnsafeBufferPointer { output?.write($0.baseAddress! + written, maxLength: count - written) ?? -1 }
                    if size <= 0 { break }
                    written += size
                }
                if written == count { copied += count; continue }
                memoryBody = Data(((try? Data(contentsOf: fileURL)) ?? Data()).prefix(copied))
            }
            memoryBody?.append(contentsOf: buffer.prefix(count))
        }
        if let memoryBody {
            removeForwardedBodyFile()
            forwardedRequest.httpBodyStream = nil
            forwardedRequest.httpBody = memoryBody
            return
        }
''' + s[b:]

# --- log after the answer (5), error code (10), cancelled (17)
s = s.replace('''        response: HTTPURLResponse?,
        error: Error?
    ) {

        let completedAt =
            Date()
''', '''        response: HTTPURLResponse?,
        error: Error?,
        completedAt: Date
    ) {
''')
s = s.replace('''                error:
                    error?.localizedDescription,''', '''                error: error.map(Self.describe),''')

# --- delegate
d = s.index("extension APIObservabilityURLProtocol:\n    URLSessionDataDelegate")
s = s[:d] + r'''extension APIObservabilityURLProtocol {

    /// "The request timed out. [NSURLErrorDomain -1001]": the code is the same in every language.
    static func describe(_ error: Error) -> String {
        let error = error as NSError
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return "cancelled" }
        return "\(error.localizedDescription) [\(error.domain) \(error.code)]"
    }

    func logOnce(response: HTTPURLResponse?, error: Error?) {
        guard !isLogged else { return }
        isLogged = true
        let completedAt = Date()
        Self.logQueue.async { self.captureResponse(response: response, error: error, completedAt: completedAt) }
    }

    func received(_ response: URLResponse) {
        guard !stopped else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    func received(_ data: Data) {
        if let configuration = captureConfiguration, !isLogged,
           configuration.logResponseBody || (configuration.uploadLogs && configuration.uploadResponseBody) {
            let remaining = max(0, configuration.maxBodySize - responseData.count)
            responseBodyTruncated = responseBodyTruncated || data.count > remaining
            responseData.append(data.prefix(remaining))
        }
        guard !stopped else { return }
        client?.urlProtocol(self, didLoad: data)
    }

    func finished(_ task: URLSessionTask, error: Error?) {
        let wasStopped = stopped
        if !wasStopped {
            if let error { client?.urlProtocol(self, didFailWithError: error) } else { client?.urlProtocolDidFinishLoading(self) }
        }
        logOnce(response: task.response as? HTTPURLResponse, error: error)
        if !(wasStopped && handedOverBody) { removeForwardedBodyFile() }
    }

    func newBodyStream() -> InputStream? {
        stateLock.withLock { forwardedBodyFileURL }.flatMap { InputStream(url: $0) }
    }

    func redirected(_ response: HTTPURLResponse, to newRequest: URLRequest) {
        let next = (newRequest as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        URLProtocol.removeProperty(forKey: Self.handledKey, in: next)
        // Same ID twice = the backend keeps only the first log and drops the real answer.
        if addedRequestId { next.setValue(nil, forHTTPHeaderField: "X-Request-ID") }
        if response.statusCode == 307 || response.statusCode == 308,
           let file = stateLock.withLock({ forwardedBodyFileURL }) {
            handedOverBody = true
            URLProtocol.setProperty(file.path, forKey: Self.bodyFileKey, in: next)
            next.httpBodyStream = InputStream(url: file)
        }
        logOnce(response: response, error: nil)
        client?.urlProtocol(self, wasRedirectedTo: next as URLRequest, redirectResponse: response)
    }

    func challenged(_ session: URLSession, _ task: URLSessionTask, _ challenge: URLAuthenticationChallenge,
                    _ answer: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // Variant "direct": ask the app's own delegate object.
        if let delegate = appDelegate {
            if let taskDelegate = delegate as? URLSessionTaskDelegate,
               taskDelegate.responds(to: #selector(URLSessionTaskDelegate.urlSession(_:task:didReceive:completionHandler:))) {
                taskDelegate.urlSession?(session, task: task, didReceive: challenge, completionHandler: answer)
            } else if delegate.responds(to: #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))) {
                delegate.urlSession?(session, didReceive: challenge, completionHandler: answer)
            } else {
                answer(.performDefaultHandling, nil)
            }
            return
        }
        // Variant "client": the way URLProtocol offers.
        guard ProcessInfo.processInfo.environment["CHALLENGE"] == "client" else { return answer(.performDefaultHandling, nil) }
        let sender = ChallengeSender(answer)
        challengeSender = sender
        client?.urlProtocol(self, didReceive: URLAuthenticationChallenge(authenticationChallenge: challenge, sender: sender))
    }
}

final class ChallengeSender: NSObject, URLAuthenticationChallengeSender, @unchecked Sendable {
    private var answer: ((URLSession.AuthChallengeDisposition, URLCredential?) -> Void)?
    init(_ answer: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) { self.answer = answer }
    private func send(_ name: String, _ d: URLSession.AuthChallengeDisposition, _ c: URLCredential?) {
        FileHandle.standardError.write(Data("  sender: \(name)\n".utf8))
        answer?(d, c); answer = nil
    }
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) { send("use", .useCredential, credential) }
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) { send("continue", .useCredential, nil) }
    func cancel(_ challenge: URLAuthenticationChallenge) { send("cancel", .cancelAuthenticationChallenge, nil) }
    func performDefaultHandling(for challenge: URLAuthenticationChallenge) { send("default", .performDefaultHandling, nil) }
    func rejectProtectionSpaceAndContinue(with challenge: URLAuthenticationChallenge) { send("reject", .rejectProtectionSpace, nil) }
}

/// One long-living session that sends the copies. One per app configuration, with the app's
/// own cookies, cache and timeouts.
final class ForwardingSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let idHeader = "X-APIObservability-Session"
    static let shared = ForwardingSession(.default, nil)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [String: ForwardingSession] = [:]

    weak var appDelegate: URLSessionDelegate?
    private let lock = NSLock()
    private var loaders: [Int: APIObservabilityURLProtocol] = [:]
    private var session: URLSession!

    init(_ configuration: URLSessionConfiguration, _ delegate: URLSessionDelegate?) {
        super.init()
        appDelegate = delegate
        let copy = configuration.copy() as! URLSessionConfiguration
        copy.protocolClasses = []
        session = URLSession(configuration: copy, delegate: self, delegateQueue: nil)
    }
    static func register(_ configuration: URLSessionConfiguration, _ delegate: URLSessionDelegate?) -> String {
        let id = UUID().uuidString
        lock.withLock { known[id] = ForwardingSession(configuration, delegate) }
        return id
    }
    static func find(_ id: String?) -> ForwardingSession { lock.withLock { id.flatMap { known[$0] } } ?? shared }

    func start(_ request: URLRequest, for loader: APIObservabilityURLProtocol) -> URLSessionTask {
        let task = session.dataTask(with: request)
        lock.withLock { loaders[task.taskIdentifier] = loader }
        return task
    }
    private func loader(_ task: URLSessionTask) -> APIObservabilityURLProtocol? { lock.withLock { loaders[task.taskIdentifier] } }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        loader(dataTask)?.received(response)
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { loader(dataTask)?.received(data) }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let loader = lock.withLock { loaders.removeValue(forKey: task.taskIdentifier) }
        loader?.finished(task, error: error)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        loader(task)?.redirected(response, to: request)
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        completionHandler(loader(task)?.newBodyStream())
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let loader = loader(task) else { return completionHandler(.performDefaultHandling, nil) }
        loader.challenged(session, task, challenge, completionHandler)
    }
}
'''
(root / P).write_text(s)

edit("APIObservability.swift", [
('''        _ configuration: URLSessionConfiguration
    ) -> URLSessionConfiguration {''', '''        _ configuration: URLSessionConfiguration, delegate: URLSessionDelegate? = nil
    ) -> URLSessionConfiguration {'''),
('''        configured.protocolClasses = protocols
''', '''        configured.protocolClasses = protocols
        // FORWARD=default is the simple variant: every copy goes through one .default session.
        if ProcessInfo.processInfo.environment["FORWARD"] != "default" {
            var headers = configured.httpAdditionalHeaders ?? [:]
            headers[ForwardingSession.idHeader] = ForwardingSession.register(configuration, delegate)
            configured.httpAdditionalHeaders = headers
        }
''')])

# 8: a number JSON cannot hold is refused when the event is made.
edit("Analytics/AnalyticsModels.swift", [
("        case let value as Double: self = .double(value)\n", "        case let value as Double where value.isFinite: self = .double(value)\n"),
("        case let value as Float: self = .double(Double(value))\n", "        case let value as Float where value.isFinite: self = .double(Double(value))\n")])

# 4: the flag has its own lock; the store appends one line per event.
edit("Analytics/APIAnalytics.swift", [
("    private var debug = false\n", '''    private let debugLock = NSLock()
    private var storedDebug = false
    private var debug: Bool {
        get { debugLock.withLock { storedDebug } }
        set { debugLock.withLock { storedDebug = newValue } }
    }
'''),
("        queue.sync { debug }\n", "        debug\n")])
edit("Analytics/AnalyticsEventStore.swift", [
('''        events = data.flatMap { try? JSONDecoder().decode([PendingAnalyticsEvent].self, from: $0) } ?? []
''', '''        events = (data ?? Data()).split(separator: 10).compactMap { try? JSONDecoder().decode(PendingAnalyticsEvent.self, from: $0) }
'''),
('''            events.removeFirst(events.count - Self.maxEvents)
        }
        save()''', '''            events.removeFirst(events.count - Self.maxEvents + 100)
            save()
            return
        }
        appendLine(event)'''),
('''            try JSONEncoder().encode(events).write(to: fileURL, options: .atomic)''',
 '''            var data = Data()
            for event in events { data.append(try JSONEncoder().encode(event)); data.append(10) }
            try data.write(to: fileURL, options: .atomic)'''),
("    private func save() {", '''    private func appendLine(_ event: PendingAnalyticsEvent) {
        guard var line = try? JSONEncoder().encode(event) else { return }
        line.append(10)
        guard let handle = try? FileHandle(forWritingTo: fileURL) else { return save() }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line)
    }

    private func save() {''')])

# 7: the handler gets its own stack (main thread only: a signal stack belongs to one thread).
edit("Analytics/AnalyticsCrashReporter.swift", [
("        prepareSignalHandlerBuffers()\n", '''        prepareSignalHandlerBuffers()
        var signalStack = stack_t()
        signalStack.ss_sp = UnsafeMutableRawPointer.allocate(byteCount: 128 * 1024, alignment: 16)
        signalStack.ss_size = 128 * 1024
        sigaltstack(&signalStack, nil)
'''),
("            action.sa_flags = SA_SIGINFO\n", "            action.sa_flags = SA_SIGINFO | SA_ONSTACK\n")])

# 16: the report is saved while the app is still frozen and replaced when it recovers.
edit("Performance/PerformanceMonitor.swift", [
("        queue.asyncAfter(deadline: .now() + HangDetector.threshold) { hangDetector.checkStuck() }\n",
'''        queue.asyncAfter(deadline: .now() + HangDetector.threshold) {
            hangDetector.checkStuck()
            self.saveOpenHang(hangDetector)
        }
'''),
('''            queue.async {
                if let event = hangDetector.pongReceived(''', '''            queue.async {
                self.removeOpenHang()
                if let event = hangDetector.pongReceived('''),
("    /// CPU hotspots and memory spikes, every 5 s.\n", '''    private func saveOpenHang(_ detector: HangDetector) {
        guard let settings, let store, let stack = detector.openHangStack else { return }
        let event = PerformanceEvent(
            kind: .hang, value: HangDetector.threshold * 1000, screen: currentScreen(),
            metrics: ["app_killed": .bool(true)], frames: stack
        )
        let payload = PerformanceReportBuilder.makeIssue(event, device: settings.device, images: images.images(covering: stack))
        store.save(payload)
        openHangId = payload.reportId
    }

    private func removeOpenHang() {
        guard let openHangId, let store else { return }
        store.remove(store.issuesDirectory.appendingPathComponent("\\(openHangId).json"))
        self.openHangId = nil
    }

    /// CPU hotspots and memory spikes, every 5 s.
'''),
("    private var isUploading = false\n", "    private var isUploading = false\n    private var openHangId: String?\n")])
edit("Performance/HangDetector.swift", [
("    private var hangStack: [UInt64]?\n", "    private var hangStack: [UInt64]?\n    var openHangStack: [UInt64]? { hangStack }\n")])
