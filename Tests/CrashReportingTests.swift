// Crash reporting tests: marker parsing, binary image capture, payload building,
// the pending store cap, the uploader's keep/delete rules, and a real crash in a
// child process to prove the signal handler writes the stack.
// Run with `bash scripts/test-crash-reporting.sh` (macOS, no simulator needed).
import Foundation

/// Answers crash uploads by URL path: /s202, /s422, /s500, /s429; /offline fails like no network.
private final class MockCrashServer: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        guard path != "/offline", let url = request.url, let status = Int(path.dropFirst(2)) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main
enum CrashReportingTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError(message) }
    }

    static func main() throws {
        // Child mode: install the handlers and crash, so the parent can read the marker.
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "crash-child" {
            crashOnPurpose(markerPath: CommandLine.arguments[2])
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "overflow-child" {
            AnalyticsCrashReporter.install(markerURL: URL(fileURLWithPath: CommandLine.arguments[2]))
            exit(Int32(truncatingIfNeeded: overflowStack(1)))
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("crash-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        try testMarkerParsing(directory)
        testBinaryImages()
        testPayload()
        testPendingStoreCap(directory)
        testUploader(directory)
        testCrashesURL()
        try testRealSignalCrash(directory)
        try testStackOverflow(directory)
        print("Crash reporting tests passed")
    }

    // MARK: - Marker

    static func testMarkerParsing(_ directory: URL) throws {
        let marker = AnalyticsCrashReporter.markerURL(in: directory)

        try "signal\n11\n0x104a00300\n0x104a00324\n".write(to: marker, atomically: true, encoding: .utf8)
        let signal = AnalyticsCrashReporter.takePendingReport(markerURL: marker)
        check(signal?.properties["signal"] == .string("SIGSEGV"), "Signal name not parsed")
        check(signal?.properties["signal_number"] == .int(11), "Signal number not parsed")
        check(signal?.frames == [0x104a00300, 0x104a00324], "Signal frames not parsed")
        check(!FileManager.default.fileExists(atPath: marker.path), "Marker was not deleted")

        try "exception\nNSRangeException\nindex 5 beyond bounds\n0x1a2b\n0xZZ\n0x3c\n"
            .write(to: marker, atomically: true, encoding: .utf8)
        let exception = AnalyticsCrashReporter.takePendingReport(markerURL: marker)
        check(exception?.properties["exception_name"] == .string("NSRangeException"), "Exception name lost")
        check(exception?.properties["exception_reason"] == .string("index 5 beyond bounds"), "Reason lost")
        check(exception?.frames == [0x1a2b, 0x3c], "Exception frames wrong (bad line must be skipped)")

        // Marker of an older SDK version: no addresses, still a valid crash.
        try "signal\n6\n".write(to: marker, atomically: true, encoding: .utf8)
        let old = AnalyticsCrashReporter.takePendingReport(markerURL: marker)
        check(old?.properties["signal"] == .string("SIGABRT"), "Old marker no longer parses")
        check(old?.frames == [], "Old marker should have no frames")
    }

    // MARK: - Binary images

    static func testBinaryImages() {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        // For a command line tool, the "bundle" is the folder of the executable.
        let images = CrashContext.loadedBinaryImages(appBundlePath: Bundle.main.bundlePath)
        let own = images.first { $0.name == executable.lastPathComponent }
        check(own != nil, "The test binary's own image was not found")
        check(own?.isApp == true, "The test binary is inside appBundlePath, isApp must be true (bundle \(Bundle.main.bundlePath))")
        check(own?.uuid.count == 36 && own?.uuid == own?.uuid.uppercased(), "UUID not uppercase with dashes")
        check(own?.size != "0x0" && own?.loadAddress.hasPrefix("0x") == true, "Size/load address missing")
        check(images.contains { $0.name == "libSystem.B.dylib" && !$0.isApp }, "System library must not be isApp")
        check(CrashContext.isInsideApp(path: "/private/var/a/My.app/My", appBundlePath: "/var/a/My.app"),
              "/private/var and /var must match")
        check(!CrashContext.isInsideApp(path: "/var/a/My.app2/X", appBundlePath: "/var/a/My.app"),
              "A sibling folder must not count as the app")

        // The address of a function in this binary lies inside its image.
        let address = UInt64(UInt(bitPattern: unsafeBitCast(testFunctionPointer, to: UnsafeRawPointer.self)))
        check(own?.contains(address: address) == true, "Own function address is outside its image")
    }

    static let testFunctionPointer: @convention(c) () -> Void = { }

    // MARK: - Payload

    static func testPayload() {
        let app = CrashContext.BinaryImage(
            name: "MyApp", uuid: "4C4C44F2-5555-3144-A1E3-A808816DDC31",
            loadAddress: "0x104a00000", size: "0x4000", isApp: true)
        let unused = CrashContext.BinaryImage(
            name: "Unused", uuid: "11111111-2222-3333-4444-555555555555",
            loadAddress: "0x200000000", size: "0x1000", isApp: false)
        let context = CrashContext(
            appVersion: "1.2.0", buildNumber: "34", osVersion: "18.1",
            deviceModel: "iPhone16,1", binaryImages: [app, unused])
        let report = AnalyticsCrashReporter.Report(
            properties: ["crash_type": .string("signal"), "signal": .string("SIGSEGV")],
            frames: [0x104a00300, 0x104a00324],
            occurredAt: Date(timeIntervalSince1970: 0))

        let payload = CrashReportPayload.make(report: report, context: context, anonymousId: "anon", isDebug: true)
        check(payload?.frames.map(\.address) == ["0x104a00300", "0x104a00324"], "Frames not hex strings")
        check(payload?.binaryImages == [app], "Only images that contain a frame must be sent")
        check(payload?.signal == "SIGSEGV" && payload?.crashType == "signal", "Crash type/signal wrong")
        check(payload?.appVersion == "1.2.0" && payload?.buildNumber == "34", "Versions missing")
        check(payload?.occurredAt == "1970-01-01T00:00:00.000Z", "occurredAt not ISO-8601")
        check(payload?.crashId.count == 36, "crashId is not a UUID")

        let oldReport = AnalyticsCrashReporter.Report(properties: report.properties)
        check(CrashReportPayload.make(report: oldReport, context: context, anonymousId: nil, isDebug: false) == nil,
              "A report without frames must not be sent (backend needs a frame)")
    }

    // MARK: - Pending store

    static func testPendingStoreCap(_ directory: URL) {
        let store = PendingCrashStore(supportDirectory: directory.appendingPathComponent("cap"))
        var ids: [String] = []
        for index in 0..<11 {
            let payload = samplePayload()
            ids.append(payload.crashId)
            store.save(payload)
            // Distinct modification dates so "oldest" is well defined.
            let date = Date(timeIntervalSince1970: TimeInterval(1_000 + index))
            let file = store.directory.appendingPathComponent("\(payload.crashId).json")
            try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        let names = store.files().map { $0.deletingPathExtension().lastPathComponent }
        check(names.count == 10, "Store must keep 10 files, has \(names.count)")
        check(!names.contains(ids[0]), "The oldest report was not removed")
        check(names.last == ids[10], "The newest report is missing")
    }

    // MARK: - Uploader

    static func testUploader(_ directory: URL) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockCrashServer.self]
        let uploader = CrashReportUploader(session: URLSession(configuration: configuration))

        let cases: [(path: String, kept: Bool)] = [
            ("/s202", false), ("/s422", false), ("/s500", true), ("/s429", true), ("/offline", true),
        ]
        for (path, kept) in cases {
            let store = PendingCrashStore(supportDirectory: directory.appendingPathComponent("up\(path)"))
            let payload = samplePayload()
            store.save(payload)
            let done = DispatchSemaphore(value: 0)
            uploader.uploadPending(from: store, to: URL(string: "https://crash.test\(path)")!, apiKey: "k") {
                done.signal()
            }
            check(done.wait(timeout: .now() + 10) == .success, "Upload \(path) timed out")
            let remaining = store.files().map { $0.deletingPathExtension().lastPathComponent }
            check(remaining == (kept ? [payload.crashId] : []), "\(path): file kept=\(!remaining.isEmpty), expected \(kept)")
        }
        // A kept report is sent again later with the same crashId (backend de-duplicates).
        let retryStore = PendingCrashStore(supportDirectory: directory.appendingPathComponent("up/s500"))
        let file = retryStore.files().first
        let saved = file.flatMap { try? JSONDecoder().decode(CrashReportPayload.self, from: Data(contentsOf: $0)) }
        check(saved?.crashId == file?.deletingPathExtension().lastPathComponent, "crashId changed on retry")
    }

    static func testCrashesURL() {
        let url = CrashReportUploader.crashesURL(
            analyticsEndpoint: URL(string: "https://api.example.com/api/v1/analytics/events")!)
        check(url?.absoluteString == "https://api.example.com/api/v1/crashes", "Crash URL wrong: \(String(describing: url))")
        let prefixed = CrashReportUploader.crashesURL(
            analyticsEndpoint: URL(string: "http://localhost:3001/obs/api/v1/analytics/events")!)
        check(prefixed?.absoluteString == "http://localhost:3001/obs/api/v1/crashes", "Path prefix lost")
    }

    // MARK: - Real crash

    /// Crashes a child copy of this binary and checks the marker it leaves: frame 0
    /// must be inside this binary (the crashing function), as hex lines.
    static func testRealSignalCrash(_ directory: URL) throws {
        let marker = directory.appendingPathComponent("child.marker")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["crash-child", marker.path]
        try child.run()
        child.waitUntilExit()
        check(child.terminationReason == .uncaughtSignal, "Child did not die from a signal")

        let report = AnalyticsCrashReporter.takePendingReport(markerURL: marker)
        check(report?.properties["signal"] == .string("SIGSEGV"), "Child marker has no SIGSEGV")
        let frames = report?.frames ?? []
        check(frames.count >= 2, "Child marker has \(frames.count) frames, expected a stack")

        // The child saved its own context (as the SDK does each launch): frame 0, the
        // crashing instruction, must be inside the child's own binary image.
        let context = CrashContext.load(from: URL(fileURLWithPath: marker.path + ".context"))
        let executableName = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().lastPathComponent
        let own = context?.binaryImages.first { $0.name == executableName }
        check(own?.contains(address: frames[0]) == true, "Frame 0 is not in the crashing binary")
        let payload = CrashReportPayload.make(report: report!, context: context, anonymousId: nil, isDebug: false)
        check(payload?.binaryImages.contains { $0.name == executableName } == true, "Payload lost the app image")
        print("  child crash frames: \(frames.prefix(4).map { "0x" + String($0, radix: 16) })")
    }

    /// Endless recursion on the main thread leaves no stack for the handler: it needs its own.
    static func testStackOverflow(_ directory: URL) throws {
        let marker = directory.appendingPathComponent("overflow.marker")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["overflow-child", marker.path]
        try child.run()
        child.waitUntilExit()
        check(child.terminationReason == .uncaughtSignal, "Child did not die from a signal")
        let report = AnalyticsCrashReporter.takePendingReport(markerURL: marker)
        check(report != nil, "A stack overflow on the main thread was not recorded")
        check((report?.frames.count ?? 0) > 10, "The stack overflow has no stack")
    }

    /// The array and the addition after the call keep the compiler from making it a loop.
    @inline(never)
    static func overflowStack(_ depth: Int) -> Int {
        let values = [depth, depth + 1]
        return overflowStack(depth + 1) + values[depth % 2]
    }

    @inline(never)
    static func crashOnPurpose(markerPath: String) -> Never {
        CrashContext.current().save(to: URL(fileURLWithPath: markerPath + ".context"))
        AnalyticsCrashReporter.install(markerURL: URL(fileURLWithPath: markerPath))
        let pointer = UnsafeMutablePointer<Int>(bitPattern: 8)
        pointer!.pointee = 42 // SIGSEGV: writes to an unmapped address.
        exit(0)
    }

    static func samplePayload() -> CrashReportPayload {
        let report = AnalyticsCrashReporter.Report(
            properties: ["crash_type": .string("signal"), "signal": .string("SIGSEGV")], frames: [0x1])
        return CrashReportPayload.make(report: report, context: nil, anonymousId: nil, isDebug: false)!
    }
}
