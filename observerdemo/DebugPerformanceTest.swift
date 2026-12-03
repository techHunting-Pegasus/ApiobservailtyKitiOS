//
//  DebugPerformanceTest.swift
//  observerdemo
//
//  DEBUG-only actions that create each kind of performance problem on purpose,
//  to check the dashboard's Performance page end to end. Each problem lives in
//  its own small function, so the dashboard shows a clear file:line for it.
//  `-APIObsPerfTest` launch argument: runs all four once, a few seconds apart.
//

#if DEBUG
import UIKit

enum DebugPerformanceTest {

    /// Data kept alive by "Allocate 300 MB" until it is freed 60 s later.
    private static var heldBlocks: [Data] = []

    /// Runs the four actions one after another when started with `-APIObsPerfTest`.
    static func runAllIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains("-APIObsPerfTest") else { return }
        let main = DispatchQueue.main
        main.asyncAfter(deadline: .now() + 3) { leakAScreen() }
        main.asyncAfter(deadline: .now() + 8) { burnCPUForFiveSeconds() }
        main.asyncAfter(deadline: .now() + 18) { allocate300Megabytes() }
        main.asyncAfter(deadline: .now() + 26) { blockMainThreadForThreeSeconds() }
    }

    /// Presents a screen that keeps itself alive, then closes it: a leak.
    static func leakAScreen() {
        guard let top = topViewController() else { return }
        let leaky = LeakyViewController()
        top.present(leaky, animated: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            leaky.dismiss(animated: false)
        }
    }

    /// Keeps one CPU core busy for 5 s on a background queue: a CPU hotspot.
    static func burnCPUForFiveSeconds() {
        DispatchQueue.global(qos: .userInitiated).async {
            _ = busyLoop(seconds: 5)
        }
    }

    /// The hot function the dashboard should point at. Plain integer math in a
    /// `while` loop, so the CPU really spends its time on these lines (a `for in`
    /// would spend it inside Swift's iterator in Debug builds).
    @inline(never)
    nonisolated static func busyLoop(seconds: TimeInterval) -> UInt64 {
        let end = Date().addingTimeInterval(seconds)
        var value: UInt64 = 1
        while Date() < end {
            var step = 0
            while step < 5_000_000 {
                value = value &* 6_364_136_223_846_793_005 &+ 1
                step += 1
            }
        }
        return value
    }

    /// Keeps 300 MB (written, so it really counts) for 60 s: a memory spike.
    /// Why 60 s: the allocation report (profiling builds) runs once a minute and
    /// only sees memory that is still held, so the blocks must outlive one check.
    static func allocate300Megabytes() {
        heldBlocks = makeBlocks(count: 300)
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
            heldBlocks = []
        }
    }

    /// 1 MB blocks filled with data; the allocating line for memory hotspots.
    @inline(never)
    private static func makeBlocks(count: Int) -> [Data] {
        (0..<count).map { _ in Data(repeating: 1, count: 1_048_576) }
    }

    /// Sleeps on the main thread: the app freezes for 3 s, a hang.
    static func blockMainThreadForThreeSeconds() {
        Thread.sleep(forTimeInterval: 3)
    }

    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.keyWindow?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}

/// A screen with a retain cycle: it stores a closure that captures itself
/// strongly, so it is never released after it is closed.
final class LeakyViewController: UIViewController {

    private var onClose: (() -> Void)?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemOrange
        onClose = { self.view.backgroundColor = .systemRed } // The leak: strong self.
    }
}
#endif
