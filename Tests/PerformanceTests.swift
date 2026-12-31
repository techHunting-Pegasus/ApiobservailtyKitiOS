// Performance monitoring tests: Mach readers, the stack sampler on a real
// thread, CPU hotspot grouping, the leak rules, the allocation tables, MetricKit
// JSON conversion, battery drain math, payloads, store caps and upload rules.
// Run with `bash scripts/test-performance.sh` (macOS, no simulator needed).
import Darwin
import Foundation

/// Answers uploads by the first path component: /s202/..., /s422/..., /s500/...; /offline/... fails like no network.
private final class MockPerformanceServer: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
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
}

// MARK: - A thread spinning in a known function

private final class SpinState: @unchecked Sendable {
    var thread: thread_t = 0
    /// A raw flag: reading a class property would call the Swift runtime's
    /// access checks, and the sampled PC would land there instead of in the loop.
    let running: UnsafeMutablePointer<Bool> = {
        let flag = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
        flag.initialize(to: true)
        return flag
    }()
    let started = DispatchSemaphore(value: 0)
}

/// Busy loop with a name the test looks for in the captured stack.
@inline(never)
private func performanceTestSpinFunction(_ running: UnsafeMutablePointer<Bool>) {
    var counter = 0
    while running.pointee {
        counter &+= 1
    }
    _ = counter
}

@main
enum PerformanceTests {
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError(message) }
    }

    static func main() throws {
        // Child mode: freeze the main thread, so the parent can kill a frozen app.
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "freeze-child" {
            freezeMainThread(directory: CommandLine.arguments[2], seconds: Double(CommandLine.arguments[3])!)
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("performance-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        testResourceReader()
        testStackSampler()
        testHangDetector()
        testCPUHotspotGrouping()
        testLeakDecision()
        testAllocationTable()
        testAllocationTrackerEvents()
        testMetricKitConversion()
        testBatteryDrain()
        testMemorySpikeRule()
        testPayloadBuilder()
        testStoreCaps(directory)
        testUploader(directory)
        try testAppKilledWhileFrozen(directory)
        testEndpoints()
        testLiveMallocHook() // Last: it installs the real hook in this process.
        print("Performance tests passed")
    }

    // MARK: - Readers

    static func testResourceReader() {
        let before = ResourceReader.memoryFootprint()
        check(before > 0, "footprint should be > 0")
        check(ResourceReader.cpuPercent() >= 0, "CPU % should be >= 0")

        // 50 MB written byte by byte so the pages really count in the footprint.
        let block = UnsafeMutablePointer<UInt8>.allocate(capacity: 50 * 1_048_576)
        block.initialize(repeating: 7, count: 50 * 1_048_576)
        let after = ResourceReader.memoryFootprint()
        check(after >= before + 40 * 1_048_576, "footprint did not grow by ~50 MB (\(before) -> \(after))")
        block.deallocate()
    }

    static func testStackSampler() {
        let state = SpinState()
        let thread = Thread {
            state.thread = mach_thread_self()
            state.started.signal()
            performanceTestSpinFunction(state.running)
        }
        thread.start()
        state.started.wait()
        usleep(50_000)

        let stack = ThreadStackSampler.captureStack(of: state.thread)
        state.running.pointee = false
        check(!stack.isEmpty, "no stack captured from the spinning thread")
        check(symbolName(stack[0]).contains("performanceTestSpinFunction"),
              "frame 0 (exact PC) should be in the spin function, got \(symbolName(stack[0]))")

        let current = mach_thread_self()
        check(ThreadStackSampler.captureStack(of: current).isEmpty, "sampling the current thread must return []")
        mach_port_deallocate(mach_task_self_, current)
        check(ThreadStackSampler.stripPointerAuthentication(0xABCD_0001_0000_1234) == 0x1_0000_1234, "PAC bits not stripped")
    }

    /// A spinning thread stands in for a stuck main thread.
    static func testHangDetector() {
        let state = SpinState()
        let thread = Thread {
            state.thread = mach_thread_self()
            state.started.signal()
            performanceTestSpinFunction(state.running)
        }
        thread.start()
        state.started.wait()
        defer { state.running.pointee = false }

        let detector = HangDetector(mainThread: state.thread)
        let start = Date()
        check(detector.tick(now: start), "first tick must send a ping")
        check(!detector.tick(now: start.addingTimeInterval(1)), "no second ping while one is in flight")
        detector.checkStuck(now: start.addingTimeInterval(2.05))
        let hang = detector.pongReceived(at: start.addingTimeInterval(3), screen: "Home")
        check(hang?.kind == .hang && hang?.value == 3000, "a 3 s hang must be reported in ms, got \(String(describing: hang?.value))")
        check(hang.map { !$0.frames.isEmpty } == true, "the hang must carry the stuck thread's stack")

        // The answer came after 0.1 s but was handled after the 2 s check: a false alarm.
        check(detector.tick(now: start.addingTimeInterval(40)), "a new ping")
        detector.checkStuck(now: start.addingTimeInterval(42.05))
        check(detector.pongReceived(at: start.addingTimeInterval(40.1), screen: nil) == nil, "a late handled answer is no hang")

        check(detector.tick(now: start.addingTimeInterval(4)), "a new ping after the answer")
        check(detector.pongReceived(at: start.addingTimeInterval(4.2), screen: nil) == nil, "a quick answer is no hang")
        detector.setInBackground(true)
        check(!detector.tick(now: start.addingTimeInterval(5)), "no pings in the background")
    }

    private static func symbolName(_ address: UInt64) -> String {
        var info = Dl_info()
        guard dladdr(UnsafeRawPointer(bitPattern: UInt(address)), &info) != 0, let name = info.dli_sname else { return "?" }
        return String(cString: name)
    }

    static func testCPUHotspotGrouping() {
        // App code is 0x1000..<0x2000; 0x9xxx is system code.
        let isApp: (UInt64) -> Bool = { (0x1000..<0x2000).contains($0) }
        let stacks: [[UInt64]] = [
            [0x9000, 0x1100, 0x1500], [0x9004, 0x1200], [0x1100, 0x1500], [0x9008, 0x1100], [0x9999],
        ]
        let result = CPUHotspotDetector.mostFrequentAppStack(stacks, isAppCode: isApp)
        check(result?.hits == 3, "0x1100 is the first app frame of 3 stacks")
        check(result?.stack == [0x9000, 0x1100, 0x1500], "the first stack of the biggest group is reported")
        check(CPUHotspotDetector.mostFrequentAppStack([[0x9000]], isAppCode: isApp) == nil, "no app frame -> nil")

        // Grouped by function: two PCs inside the same function are one hotspot.
        let byFunction = CPUHotspotDetector.mostFrequentAppStack(
            [[0x1100], [0x1104], [0x1500]], isAppCode: isApp, functionStart: { $0 & ~0xFF }
        )
        check(byFunction?.hits == 2, "PCs in the same function must be grouped")
    }

    // MARK: - Leaks

    static func testLeakDecision() {
        check(LeakDecision.isLeaked(isAlive: true, hasWindow: false, hasParent: false, isPresented: false, alreadyReported: false),
              "alive, off screen, no parent, not presented -> leak")
        check(!LeakDecision.isLeaked(isAlive: false, hasWindow: false, hasParent: false, isPresented: false, alreadyReported: false), "released -> no leak")
        check(!LeakDecision.isLeaked(isAlive: true, hasWindow: true, hasParent: false, isPresented: false, alreadyReported: false), "in a window -> no leak")
        check(!LeakDecision.isLeaked(isAlive: true, hasWindow: false, hasParent: true, isPresented: false, alreadyReported: false), "has parent -> no leak")
        check(!LeakDecision.isLeaked(isAlive: true, hasWindow: false, hasParent: false, isPresented: true, alreadyReported: false), "presented -> no leak")
        check(!LeakDecision.isLeaked(isAlive: true, hasWindow: false, hasParent: false, isPresented: false, alreadyReported: true), "reported once per class")

        check(LeakDecision.bestDefinitionSelector(["closeTapped", ".cxx_destruct", "viewDidLoad", "initWithCoder:"]) == "viewDidLoad", "viewDidLoad first")
        check(LeakDecision.bestDefinitionSelector([".cxx_destruct", "initWithNibName:bundle:"]) == "initWithNibName:bundle:", "init* before .cxx_destruct")
        check(LeakDecision.bestDefinitionSelector([".cxx_destruct", ".hidden"]) == ".cxx_destruct", ".cxx_destruct as last resort")
        check(LeakDecision.bestDefinitionSelector([".hidden"]) == nil, "selectors starting with . are skipped")

        // arm64 branch decoding (used to step from an @objc thunk to the real method).
        check(LeakDecision.branchTarget(instruction: 0x9400_0010, at: 0x1000) == 0x1040, "BL +0x40")
        check(LeakDecision.branchTarget(instruction: 0x97FF_FFFE, at: 0x1000) == 0xFF8, "BL -8 (sign extension)")
        check(LeakDecision.branchTarget(instruction: 0x1400_0001, at: 0x1000) == 0x1004, "B +4")
        check(LeakDecision.branchTarget(instruction: 0xD503_201F, at: 0x1000) == nil, "NOP is no branch")
        check(LeakDecision.isReturn(0xD65F_03C0) && !LeakDecision.isReturn(0xD503_201F), "RET detection")
    }

    // MARK: - Allocation tables

    static func testAllocationTable() {
        let table = AllocationTable.make()
        var frames: [UInt] = [0x1000, 0x2000, 0x3000]
        let stack = frames.withUnsafeBufferPointer { table.stackIndex(frames: $0.baseAddress!, depth: 3) }
        let same = frames.withUnsafeBufferPointer { table.stackIndex(frames: $0.baseAddress!, depth: 3) }
        check(stack >= 0 && stack == same, "same frames must give the same stack index")
        check(table.frames(ofStack: Int(stack)) == [0x1000, 0x2000, 0x3000], "stack frames not stored")

        // Insert, remove on free, realloc (remove old + insert new).
        check(table.insert(address: 0x10_0000, size: 1_048_576, stack: stack), "insert failed")
        check(table.insert(address: 0x20_0000, size: 300, stack: stack), "insert failed")
        check(table.remove(address: 0x10_0000), "free of a sampled pointer must remove it")
        check(!table.remove(address: 0x10_0000), "second free must find nothing")
        table.remove(address: 0x20_0000)
        table.insert(address: 0x30_0000, size: 2_097_152, stack: stack)

        // Aggregation: max(size, interval) per sampled allocation.
        let interval: UInt = 512 * 1024
        table.insert(address: 0x40_0000, size: 1_000, stack: stack)
        table.aggregate(sampleInterval: interval)
        check(table.liveBytes[Int(stack)] == 2_097_152 + UInt64(interval), "aggregation must scale small samples to the interval")
        check(table.liveCounts[Int(stack)] == 2, "two live allocations expected")
        check(table.topStacks(minimumBytes: 1, limit: 3).first?.stack == Int(stack), "top stack wrong")
        check(table.topStacks(minimumBytes: 100 * 1_048_576, limit: 3).isEmpty, "below the minimum -> no report")

        // Full tables drop instead of crashing.
        var inserted = 0
        for index in 1...(AllocationTable.slotCount + 10) where table.insert(address: UInt(index) << 4, size: 16, stack: stack) {
            inserted += 1
        }
        check(inserted < AllocationTable.slotCount + 10 && table.counters[0] > 0, "a full slot table must drop allocations")
        var stacksFull = false
        for index in 0..<(AllocationTable.maxStacks + 10) {
            frames[0] = UInt(0x5000_0000 + index * 16)
            let result = frames.withUnsafeBufferPointer { table.stackIndex(frames: $0.baseAddress!, depth: 3) }
            if result < 0 { stacksFull = true; break }
        }
        check(stacksFull, "a full stack table must return -1")
    }

    static func testAllocationTrackerEvents() {
        let table = AllocationTable.make()
        let frames: [UInt] = [0x1000, 0x2000]
        let stack = frames.withUnsafeBufferPointer { table.stackIndex(frames: $0.baseAddress!, depth: 2) }
        for index in 0..<10 {
            table.insert(address: UInt(0x100_0000 + index * 0x10_0000), size: 1_048_576, stack: stack)
        }
        table.aggregate(sampleInterval: UInt(AllocationTracker.sampleInterval))
        let tracker = AllocationTracker()
        let now = Date()
        let events = tracker.events(from: table, screen: "Home", now: now)
        check(events.count == 1 && events[0].kind == .memoryHotspot, "one memory_hotspot expected")
        check(events[0].value == 10, "10 x 1 MB live -> 10 MB")
        check(events[0].metrics["liveAllocations"] == .int(10) && events[0].metrics["sampled"] == .bool(true), "metrics wrong")
        check(tracker.events(from: table, screen: "Home", now: now.addingTimeInterval(60)).isEmpty, "same stack within 10 min must not repeat")
    }

    // MARK: - MetricKit

    static func testMetricKitConversion() {
        let json = """
        {"callStackPerThread": true, "callStacks": [
          {"threadAttributed": false, "callStackRootFrames": [{"binaryUUID": "aaaa", "offsetIntoBinaryTextSegment": 1, "binaryName": "X", "address": 2}]},
          {"threadAttributed": true, "callStackRootFrames": [
            {"binaryUUID": "70b89f27-1634-3580-a695-57cdb41d7743", "offsetIntoBinaryTextSegment": 8192, "binaryName": "libsystem_kernel.dylib", "address": 7020000000, "sampleCount": 1,
             "subFrames": [{"binaryUUID": "4c4c44f2-5555-3144-a1e3-a808816ddc31", "offsetIntoBinaryTextSegment": 4096, "binaryName": "MyApp", "address": 4300000000,
               "subFrames": [{"binaryUUID": "4c4c44f2-5555-3144-a1e3-a808816ddc31", "offsetIntoBinaryTextSegment": 6000, "binaryName": "MyApp", "address": 4300001904}]}]}
          ]}
        ]}
        """
        let appUUID = "4C4C44F2-5555-3144-A1E3-A808816DDC31"
        guard let result = MetricKitStackConverter.convert(callStackTree: Data(json.utf8), appImageUUIDs: [appUUID]) else {
            return check(false, "MetricKit JSON not converted")
        }
        check(result.frames == [7_020_000_000, 4_300_000_000, 4_300_001_904], "frames must follow the attributed thread, innermost first")
        check(result.images.count == 2, "one image per UUID")
        let app = result.images.first { $0.uuid == appUUID }
        check(app?.isApp == true && app?.name == "MyApp", "app image not marked")
        check(app?.loadAddress == CrashContext.hex(4_300_000_000 - 4096), "load address = address - offset")
        check(app.map { image in result.frames.dropFirst().allSatisfy(image.contains(address:)) } == true, "app image must contain its frames")
        check(MetricKitStackConverter.convert(callStackTree: Data("{}".utf8), appImageUUIDs: []) == nil, "empty JSON -> nil")
    }

    // MARK: - Battery and memory rules

    static func testBatteryDrain() {
        var tracker = BatteryDrainTracker()
        let start = Date()
        let unplugged = { (level: Float) in BatteryReading(rawLevel: level, state: "unplugged") }
        check(tracker.update(unplugged(0.80), at: start) == nil, "first reading starts the window")
        check(tracker.update(unplugged(0.79), at: start.addingTimeInterval(5 * 60)) == nil, "under 10 min -> nil")
        let drain = tracker.update(unplugged(0.75), at: start.addingTimeInterval(15 * 60))
        check(drain.map { abs($0 - 20) < 0.001 } == true, "5 % in 15 min = 20 %/h, got \(String(describing: drain))")

        check(tracker.update(BatteryReading(rawLevel: 0.75, state: "charging"), at: start.addingTimeInterval(16 * 60)) == nil, "charging -> nil")
        check(tracker.update(unplugged(0.70), at: start.addingTimeInterval(30 * 60)) == nil, "charging must reset the window")

        let simulator = BatteryReading(rawLevel: -1, state: "unknown")
        check(simulator.level == nil, "-1 (Simulator) must become nil")
        var fresh = BatteryDrainTracker()
        check(fresh.update(simulator, at: start) == nil, "unknown level -> nil")

        let device = PerformanceDeviceContext(appVersion: "1", buildNumber: "1", osVersion: "1", deviceModel: "x", anonymousId: nil, isDebug: true)
        let sampler = ResourceSampler(device: device)
        var sample = sampler.makeSample(battery: unplugged(0.5), screen: "Home")
        check(sample.memoryMb > 0 && sample.batteryLevel == 0.5 && sample.batteryState == "unplugged", "sample fields wrong")
        sample.batteryDrainPerHour = 25
        check(sampler.drainReport(for: sample, now: start)?.kind == .batteryDrain, ">= 20 %/h must be reported")
        check(sampler.drainReport(for: sample, now: start.addingTimeInterval(600)) == nil, "once per hour per screen")
    }

    static func testMemorySpikeRule() {
        let mb: UInt64 = 1_048_576
        check(MemoryEventDetector.isSpike(footprint: 600 * mb, previous: 590 * mb, limit: 1000 * mb), ">= 50 % of the limit")
        check(MemoryEventDetector.isSpike(footprint: 400 * mb, previous: 200 * mb, limit: nil), "+200 MB in 5 s")
        check(!MemoryEventDetector.isSpike(footprint: 300 * mb, previous: 250 * mb, limit: nil), "+50 MB is no spike")
        check(!MemoryEventDetector.isSpike(footprint: 100 * mb, previous: nil, limit: 1000 * mb), "first check, low use")
    }

    // MARK: - Payloads, store, upload

    static let image = CrashContext.BinaryImage(name: "MyApp", uuid: "4C4C44F2-5555-3144-A1E3-A808816DDC31", loadAddress: "0x104a00000", size: "0x4000", isApp: true)
    static let otherImage = CrashContext.BinaryImage(name: "UIKitCore", uuid: "11111111-2222-3333-4444-555555555555", loadAddress: "0x180000000", size: "0x1000", isApp: false)
    static let device = PerformanceDeviceContext(appVersion: "1.2.0", buildNumber: "34", osVersion: "18.1", deviceModel: "iPhone16,1", anonymousId: "anon", isDebug: false)

    static func testPayloadBuilder() {
        let event = PerformanceEvent(
            kind: .leak, className: "MyApp.ProfileViewController", screen: "Profile",
            metrics: ["aliveAfterSeconds": .int(3)], frames: [0x104a00300], definitionAddress: 0x104a00100
        )
        let payload = PerformanceReportBuilder.makeIssue(event, device: device, images: [image, otherImage])
        check(payload.kind == .leak && payload.className == "MyApp.ProfileViewController", "kind / class wrong")
        check(payload.frames == [.init(address: "0x104a00300")], "frames must be 0x hex")
        check(payload.definitionAddress == "0x104a00100", "definitionAddress must be 0x hex")
        check(payload.binaryImages == [image], "only images containing a frame must be sent")
        check(UUID(uuidString: payload.reportId) != nil, "reportId must be a UUID")

        let json = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(payload))) as? [String: Any]
        check(json?["kind"] as? String == "leak" && json?["value"] == nil, "leak JSON wrong (no value expected)")
        let hang = PerformanceReportBuilder.makeIssue(PerformanceEvent(kind: .hang, value: 3012.46), device: device, images: [])
        check(hang.value == 3012.5 && hang.frames.isEmpty, "value rounding / empty frames wrong")
    }

    static func sample(_ index: Int) -> PerformanceSample {
        PerformanceSample(
            sampleId: UUID().uuidString.lowercased(), recordedAt: "2026-12-04T10:00:00.000Z", screen: "S\(index)",
            memoryMb: Double(index), cpuPercent: 1, batteryLevel: nil, batteryState: "unknown", batteryDrainPerHour: nil,
            lowPowerMode: false, thermalState: "nominal", appVersion: "1", osVersion: "1", deviceModel: "x",
            anonymousId: nil, isDebug: false
        )
    }

    static func issue() -> PerformanceIssuePayload {
        PerformanceReportBuilder.makeIssue(PerformanceEvent(kind: .hang, value: 2500), device: device, images: [])
    }

    static func testStoreCaps(_ directory: URL) {
        let store = PerformanceStore(supportDirectory: directory.appendingPathComponent("caps"))
        store.append((0..<1_000).map(sample))
        store.append((1_000..<PerformanceStore.maxSamples + 1).map(sample))
        let samples = store.loadSamples()
        check(samples.count == PerformanceStore.maxSamples, "samples must be capped at 2,000")
        check(samples.first?.memoryMb == 1 && samples.last?.memoryMb == 2_000, "the oldest sample must be dropped")
        store.removeSamples(ids: Set(samples.prefix(10).map(\.sampleId)))
        check(store.loadSamples().count == PerformanceStore.maxSamples - 10, "removeSamples failed")

        var first: PerformanceIssuePayload?
        for index in 0...PerformanceStore.maxIssueFiles {
            let payload = issue()
            if index == 0 { first = payload }
            store.save(payload)
            usleep(2_000) // Distinct modification times, as in real use.
        }
        let files = store.issueFiles()
        check(files.count == PerformanceStore.maxIssueFiles, "issues must be capped at 50, got \(files.count)")
        check(!files.contains { $0.lastPathComponent == "\(first!.reportId).json" }, "the oldest issue must be removed")
    }

    static func testUploader(_ directory: URL) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockPerformanceServer.self]
        let session = URLSession(configuration: configuration)

        for (path, kept) in [("s202", false), ("s422", false), ("s500", true), ("offline", true)] {
            let store = PerformanceStore(supportDirectory: directory.appendingPathComponent("upload-\(path)"))
            store.append((0..<3).map(sample))
            store.save(issue())
            let uploader = PerformanceUploader(
                samplesURL: URL(string: "https://mock/\(path)/samples")!,
                issuesURL: URL(string: "https://mock/\(path)/issues")!,
                apiKey: "obs_test", session: session
            )
            let queue = DispatchQueue(label: "test.performance.upload")
            let done = DispatchSemaphore(value: 0)
            queue.async { uploader.uploadPending(from: store, queue: queue) { done.signal() } }
            check(done.wait(timeout: .now() + 10) == .success, "upload \(path) did not finish")
            let remaining = queue.sync { (store.loadSamples().count, store.issueFiles().count) }
            check(kept ? remaining == (3, 1) : remaining == (0, 0), "\(path): kept=\(kept) expected, got \(remaining)")
        }
    }

    /// A frozen app that is killed must leave one hang report; one that recovers must not
    /// leave a second report next to the normal one.
    static func testAppKilledWhileFrozen(_ directory: URL) throws {
        for (seconds, isKilled) in [(30.0, true), (3.0, false)] {
            let folder = directory.appendingPathComponent("frozen-\(isKilled)")
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["freeze-child", folder.path, "\(seconds)"]
            try child.run()
            if isKilled {
                Thread.sleep(forTimeInterval: 7)
                kill(child.processIdentifier, SIGKILL)
            }
            child.waitUntilExit()

            let store = PerformanceStore(supportDirectory: folder)
            store.reportOpenHangOfLastRun()
            let hangs = store.issueFiles()
                .compactMap { try? JSONDecoder().decode(PerformanceIssuePayload.self, from: Data(contentsOf: $0)) }
                .filter { $0.kind == .hang }
            check(hangs.count == 1, "killed=\(isKilled): \(hangs.count) hang reports instead of 1")
            let expectedMark: AnalyticsValue? = isKilled ? .bool(true) : nil
            check(hangs[0].metrics["app_killed"] == expectedMark, "killed=\(isKilled): wrong app_killed mark")
            check(!hangs[0].frames.isEmpty, "killed=\(isKilled): the hang has no stack")
            store.reportOpenHangOfLastRun()
            check(store.issueFiles().count == hangs.count, "killed=\(isKilled): the hang was reported twice")
        }
    }

    static func freezeMainThread(directory: String, seconds: TimeInterval) -> Never {
        MainActor.assumeIsolated {
            PerformanceMonitor.shared.start(PerformanceMonitor.Settings(
                apiKey: "test", samplesURL: URL(string: "http://127.0.0.1:9/samples")!,
                issuesURL: URL(string: "http://127.0.0.1:9/issues")!, profiling: false, device: device,
                supportDirectory: URL(fileURLWithPath: directory), screenName: { "Home" }
            ))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        Thread.sleep(forTimeInterval: seconds)
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        exit(0)
    }

    /// The real malloc_logger hook: 20 x 1 MB kept alive must show as one hotspot.
    @inline(never)
    static func allocateTwentyMegabytes() -> [Data] {
        (0..<20).map { _ in Data(repeating: 1, count: 1_048_576) }
    }

    static func testLiveMallocHook() {
        let tracker = AllocationTracker()
        tracker.install()
        let blocks = allocateTwentyMegabytes()
        let events = tracker.report(screen: nil)
        tracker.uninstall()
        check(blocks.count == 20, "blocks freed too early")
        check(events.count >= 1 && (events[0].value ?? 0) >= 15, "live hook: expected a ~20 MB hotspot, got \(events.map(\.value))")
        check(!events[0].frames.isEmpty, "live hook: hotspot without frames")
    }

    static func testEndpoints() {
        let urls = PerformanceUploader.endpoints(analyticsEndpoint: URL(string: "https://host/proxy/api/v1/analytics/events")!)
        check(urls?.samples.absoluteString == "https://host/proxy/api/v1/performance/samples", "samples URL wrong")
        check(urls?.issues.absoluteString == "https://host/proxy/api/v1/performance/issues", "issues URL wrong")
    }
}
