//
//  PerformanceMonitor.swift
//  APIObservabilityKit
//
//  Wires the performance parts together and runs them on ONE serial background
//  queue (QoS utility), so the host app's main thread does almost nothing:
//
//      every 1 s   HangDetector       (one tiny block sent to main)
//      every 5 s   CPUHotspotDetector + MemoryEventDetector
//      every 60 s  ResourceSampler    (one block to main for the battery)
//                  AllocationTracker  (only with performanceProfiling)
//      every 5 min PerformanceUploader (also at start and in the background)
//      on events   LeakDetector, memory warnings, MetricKit
//
//  Every finding goes through `record(_:)`: payload -> file on disk -> upload.
//

import Darwin
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Starts and owns all performance monitoring. Its state is only touched on `queue`.
final class PerformanceMonitor: @unchecked Sendable {

    static let shared = PerformanceMonitor()

    /// What the monitor needs from the analytics configuration.
    struct Settings {
        let apiKey: String
        let samplesURL: URL
        let issuesURL: URL
        let profiling: Bool
        let device: PerformanceDeviceContext
        let supportDirectory: URL
        /// The screen the analytics part last logged; safe to call from any queue.
        let screenName: () -> String?
    }

    private let queue = DispatchQueue(label: "com.apiobservability.performance", qos: .utility)
    private var isStarted = false // Main thread only.

    // Monitor queue only.
    private var settings: Settings?
    private var store: PerformanceStore?
    private var uploader: PerformanceUploader?
    private let images = BinaryImageCache()
    private var sampler: ResourceSampler?
    private var cpuDetector: CPUHotspotDetector?
    private var hangDetector: HangDetector?
    private var isOpenHangSaved = false
    private let memoryDetector = MemoryEventDetector()
    private var allocationTracker: AllocationTracker?
    private var mainThread: thread_t = 0
    private var timers: [DispatchSourceTimer] = []
    private var notificationTokens: [NSObjectProtocol] = [] // Main thread only.
    private var isUploading = false
    #if os(iOS)
    private var metricKitReceiver: MetricKitReceiver?
    #endif

    private init() {}

    // MARK: - Start

    /// Starts monitoring once; later calls are ignored. Main thread: the main
    /// thread's port is read here and UIKit is set up here.
    @MainActor
    func start(_ settings: Settings) {
        guard !isStarted else { return }
        isStarted = true
        // Kept for the whole run (never released): the main thread lives as long as the app.
        let mainThread = mach_thread_self()
        #if canImport(UIKit)
        // Never turned off again: the host app may rely on it too.
        UIDevice.current.isBatteryMonitoringEnabled = true
        observeAppNotifications()
        LeakDetector.enable { [queue] event in queue.async { self.record(event) } }
        #endif
        queue.async { self.setUp(settings, mainThread: mainThread) }
    }

    /// Stops all monitoring. Data not sent yet stays on disk for the next start.
    /// The view controller swizzles stay installed but no longer report anything.
    @MainActor
    func stop() {
        guard isStarted else { return }
        isStarted = false
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        notificationTokens = []
        #if canImport(UIKit)
        LeakDetector.disable()
        #endif
        queue.async { self.tearDown() }
    }

    private func tearDown() {
        timers.forEach { $0.cancel() }
        timers = []
        #if os(iOS)
        metricKitReceiver?.stop()
        metricKitReceiver = nil
        #endif
        allocationTracker?.uninstall()
        allocationTracker = nil
        removeOpenHang()
        hangDetector = nil
        cpuDetector = nil
        sampler = nil
        settings = nil
    }

    /// Creates the parts and starts the timers. Monitor queue.
    private func setUp(_ settings: Settings, mainThread: thread_t) {
        self.settings = settings
        self.mainThread = mainThread
        store = PerformanceStore(supportDirectory: settings.supportDirectory)
        store?.reportOpenHangOfLastRun()
        uploader = PerformanceUploader(samplesURL: settings.samplesURL, issuesURL: settings.issuesURL, apiKey: settings.apiKey)
        sampler = ResourceSampler(device: settings.device)
        cpuDetector = CPUHotspotDetector(images: images, mainThread: mainThread)
        hangDetector = HangDetector(mainThread: mainThread)
        _ = images.images(covering: [])
        if settings.profiling {
            let tracker = AllocationTracker()
            tracker.install()
            allocationTracker = tracker
        }
        startMetricKit()
        startTimer(every: 1) { self.hangTick() }
        startTimer(every: 5) { self.quickCheck() }
        startTimer(every: 60) { self.minuteCheck() }
        startTimer(every: 5 * 60) { self.uploadPending() }
        uploadPending() // Sends what earlier launches left behind.
        APIObservabilityLogger.log("APIAnalytics: performance monitoring started")
    }

    private func startTimer(every interval: TimeInterval, _ handler: @escaping () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // Leeway lets iOS batch the wakeups with other work: less battery.
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(interval * 100)))
        timer.setEventHandler(handler: handler)
        timer.resume()
        timers.append(timer)
    }

    private func startMetricKit() {
        #if os(iOS)
        // Read now: the app's own images do not change, and MetricKit calls back on its own queue.
        let appImageUUIDs = Set(images.images.filter(\.isApp).map(\.uuid))
        metricKitReceiver = MetricKitReceiver(
            appImageUUIDs: { appImageUUIDs },
            report: { [queue] event in queue.async { self.record(event) } }
        )
        #endif
    }

    // MARK: - Checks

    /// Watchdog: ping main; HangDetector decides when it is a hang.
    private func hangTick() {
        guard let hangDetector, hangDetector.tick() else { return }
        queue.asyncAfter(deadline: .now() + HangDetector.threshold) {
            hangDetector.checkStuck()
            self.saveOpenHang(stack: hangDetector.hangStack)
        }
        DispatchQueue.main.async { [queue] in
            let answeredAt = Date()
            queue.async {
                self.removeOpenHang()
                if let event = hangDetector.pongReceived(at: answeredAt, screen: self.currentScreen()) {
                    self.record(event)
                }
            }
        }
    }

    /// The main thread is stuck right now. If the user or iOS kills the app before it
    /// recovers, nothing else would be left of this hang. Its real length is not known yet.
    private func saveOpenHang(stack: [UInt64]?) {
        guard let settings, let store, let stack, !stack.isEmpty else { return }
        let event = PerformanceEvent(
            kind: .hang, value: HangDetector.threshold * 1000, screen: currentScreen(),
            metrics: ["app_killed": .bool(true)], frames: stack
        )
        store.saveOpenHang(PerformanceReportBuilder.makeIssue(
            event, device: settings.device, images: images.images(covering: stack)
        ))
        isOpenHangSaved = true
    }

    /// The app recovered: `HangDetector` reports the hang with its real length.
    private func removeOpenHang() {
        guard isOpenHangSaved else { return }
        isOpenHangSaved = false
        store?.removeOpenHang()
    }

    /// CPU hotspots and memory spikes, every 5 s.
    private func quickCheck() {
        let screen = currentScreen()
        let spike = memoryDetector.check(
            footprint: ResourceReader.memoryFootprint(), limit: ResourceReader.memoryLimit(),
            screen: screen, mainStack: { ThreadStackSampler.captureStack(of: mainThread) }
        )
        if let spike { record(spike) }
        if let hotspot = cpuDetector?.check(cpuPercent: ResourceReader.cpuPercent(), screen: screen) {
            record(hotspot)
        }
    }

    /// The per-minute sample (battery is read on main) and allocation hotspots.
    private func minuteCheck() {
        #if canImport(UIKit)
        DispatchQueue.main.async { [queue] in
            let battery = BatteryReading.current()
            queue.async { self.saveSample(battery: battery) }
        }
        #else
        saveSample(battery: BatteryReading(rawLevel: -1, state: "unknown"))
        #endif
        allocationTracker?.report(screen: currentScreen()).forEach(record)
    }

    private func saveSample(battery: BatteryReading) {
        guard let sampler, let store else { return }
        let sample = sampler.makeSample(battery: battery, screen: currentScreen())
        store.append([sample])
        if let drain = sampler.drainReport(for: sample) { record(drain) }
    }

    // MARK: - Reports and upload

    /// Turns a finding into a payload and saves it for upload. Monitor queue.
    private func record(_ event: PerformanceEvent) {
        guard let settings, let store else { return }
        var event = event
        // MetricKit events belong to an earlier launch: today's screen would be wrong.
        if event.screen == nil, event.binaryImages == nil {
            event.screen = currentScreen()
        }
        let addresses = event.frames + [event.definitionAddress].compactMap { $0 }
        let payload = PerformanceReportBuilder.makeIssue(
            event, device: settings.device, images: images.images(covering: addresses)
        )
        store.save(payload)
        UserLogs.shared.add(UserLogFormat.performance(kind: event.kind.rawValue, value: event.value, className: event.className))
        APIObservabilityLogger.log("APIAnalytics: performance \(event.kind.rawValue) recorded\(event.className.map { " (\($0))" } ?? "")")
    }

    /// Uploads samples and reports; one upload at a time. `completion` runs on the
    /// monitor queue when done (or at once when there is nothing to start).
    private func uploadPending(completion: @escaping () -> Void = {}) {
        // `settings` is nil after `stop`.
        guard settings != nil, let store, let uploader, !isUploading else { return completion() }
        isUploading = true
        uploader.uploadPending(from: store, queue: queue) {
            self.isUploading = false
            completion()
        }
    }

    private func currentScreen() -> String? {
        settings?.screenName()
    }

    // MARK: - App lifecycle

    #if canImport(UIKit)
    private func observeAppNotifications() {
        let center = NotificationCenter.default
        notificationTokens = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                self.uploadInBackground()
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in
                self.queue.async { self.hangDetector?.setInBackground(false) }
            },
            center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { _ in
                self.queue.async { self.recordMemoryWarning() }
            },
        ]
    }

    /// The app may be killed while in the background, so send what we have. iOS
    /// suspends the app seconds after it leaves the screen; the background task
    /// asks for enough time to finish the requests. Main thread.
    private func uploadInBackground() {
        let application = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        let endTask = {
            guard task != .invalid else { return }
            application.endBackgroundTask(task)
            task = .invalid
        }
        task = application.beginBackgroundTask(withName: "APIObservability.performance", expirationHandler: endTask)
        queue.async {
            self.hangDetector?.setInBackground(true)
            self.removeOpenHang()
            self.uploadPending { DispatchQueue.main.async(execute: endTask) }
        }
    }
    #endif

    private func recordMemoryWarning() {
        record(memoryDetector.warning(
            footprint: ResourceReader.memoryFootprint(), limit: ResourceReader.memoryLimit(),
            screen: currentScreen(), mainStack: ThreadStackSampler.captureStack(of: mainThread)
        ))
    }
}
