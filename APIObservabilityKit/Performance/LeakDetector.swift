//
//  LeakDetector.swift
//  APIObservabilityKit
//
//  Finds view controllers that stay in memory after their screen was closed.
//
//  How:
//  1. When an app view controller is created, its creation stack is saved on it
//     (backtrace: a few hundred nanoseconds, no symbolication on the device).
//  2. When it disappears because it is popped or dismissed, the detector keeps
//     WEAK references to it and its child / presented controllers.
//  3. 3 s later, any of them still alive and off screen has leaked: reported
//     with its exact class, a method address (-> class file:line) and the
//     creation stack (-> where it was created).
//  Swizzling always calls the original implementation first, so app behaviour
//  never changes.
//

#if canImport(UIKit)
import MachO
import ObjectiveC
import UIKit

/// Leak detection for view controllers. Everything here runs on the main thread.
enum LeakDetector {

    /// Seconds after closing before a still-alive controller counts as leaked.
    /// Long enough for dismiss animations and deferred releases to finish.
    static let checkDelay: TimeInterval = 3
    static let maxCreationFrames = 64

    /// Receives each leak report (on main); the monitor hands it to its queue.
    private static var reportHandler: ((PerformanceEvent) -> Void)?
    private static var reportedClasses = Set<String>()
    private static var creationStackKey: UInt8 = 0

    /// Installs the swizzles once. Main thread. The report has no screen: the
    /// monitor adds it on its own queue, so main never waits for analytics.
    static func enable(report: @escaping (PerformanceEvent) -> Void) {
        reportHandler = report
        _ = installSwizzles
    }

    /// Stops reporting. The swizzles stay: removing them could break other swizzles added later.
    static func disable() {
        reportHandler = nil
    }

    private static let installSwizzles: Void = {
        swizzleInitWithNibName()
        swizzleInitWithCoder()
        UIViewController.swizzleLeakViewDidDisappear()
    }()

    // MARK: - Creation

    /// Saves where an app view controller was created. Called from the init swizzles.
    static func recordCreation(of controller: UIViewController) {
        guard reportHandler != nil, isAppClass(type(of: controller)) else { return }
        var buffer = [UnsafeMutableRawPointer?](repeating: nil, count: maxCreationFrames)
        let count = Int(backtrace(&buffer, Int32(maxCreationFrames)))
        let frames = buffer.prefix(count).compactMap { $0 }.map {
            ThreadStackSampler.stripPointerAuthentication(UInt64(UInt(bitPattern: $0)))
        }
        objc_setAssociatedObject(
            controller, &creationStackKey, frames as NSArray, .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
    }

    private static func creationStack(of controller: UIViewController) -> [UInt64]? {
        (objc_getAssociatedObject(controller, &creationStackKey) as? [NSNumber])?.map(\.uint64Value)
    }

    /// Classes from the app bundle only: UIKit's own controllers are not the app's bugs.
    private static func isAppClass(_ cls: AnyClass) -> Bool {
        let bundle = Bundle(for: cls)
        return bundle == .main || bundle.bundlePath.hasPrefix(Bundle.main.bundlePath + "/")
    }

    // MARK: - Disappear

    /// Starts the 3 s check when the controller (or an ancestor) is closed for good.
    static func controllerDidDisappear(_ controller: UIViewController) {
        guard reportHandler != nil, isClosedForGood(controller) else { return }
        let watched = withDescendants(controller)
            .filter { creationStack(of: $0) != nil }
            .map { WeakController($0) }
        guard !watched.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + checkDelay) {
            watched.forEach(check)
        }
    }

    /// Popped, dismissed, or inside a parent that is.
    private static func isClosedForGood(_ controller: UIViewController) -> Bool {
        var current: UIViewController? = controller
        while let node = current {
            if node.isMovingFromParent || node.isBeingDismissed { return true }
            current = node.parent
        }
        return false
    }

    /// The controller, its children and what it presents, recursively.
    private static func withDescendants(_ controller: UIViewController) -> [UIViewController] {
        var result = [controller]
        for child in controller.children {
            result += withDescendants(child)
        }
        if let presented = controller.presentedViewController, presented.presentingViewController === controller {
            result += withDescendants(presented)
        }
        return result
    }

    /// Reports the controller if it is still alive and unused after the delay.
    private static func check(_ reference: WeakController) {
        guard let controller = reference.value else { return } // Released: no leak.
        let className = String(reflecting: type(of: controller))
        let leaked = LeakDecision.isLeaked(
            isAlive: true,
            hasWindow: controller.viewIfLoaded?.window != nil,
            hasParent: controller.parent != nil,
            isPresented: controller.presentingViewController != nil,
            alreadyReported: reportedClasses.contains(className)
        )
        guard leaked else { return }
        reportedClasses.insert(className) // Once per class per launch.
        reportHandler?(PerformanceEvent(
            kind: .leak, className: className,
            metrics: ["aliveAfterSeconds": .int(Int(checkDelay))],
            frames: creationStack(of: controller) ?? [],
            definitionAddress: definitionAddress(of: type(of: controller))
        ))
    }

    // MARK: - Class location

    /// Address of a method declared by the class itself, inside the app's code.
    /// The backend turns it into the file and line where the class is written.
    static func definitionAddress(of cls: AnyClass) -> UInt64? {
        var count: UInt32 = 0
        guard let list = class_copyMethodList(cls, &count) else { return nil }
        defer { free(list) }

        var methods: [String: IMP] = [:]
        for index in 0..<Int(count) {
            methods[NSStringFromSelector(method_getName(list[index]))] = method_getImplementation(list[index])
        }
        guard
            let best = LeakDecision.bestDefinitionSelector(Array(methods.keys)),
            let implementation = methods[best]
        else {
            return nil
        }
        let thunk = ThreadStackSampler.stripPointerAuthentication(
            UInt64(UInt(bitPattern: unsafeBitCast(implementation, to: UnsafeRawPointer.self)))
        )
        guard let header = appImageHeader(containing: thunk) else { return nil }
        return realMethod(calledBy: thunk, header: header) ?? thunk
    }

    /// The Mach-O header of the app image (app or embedded framework) holding `address`.
    private static func appImageHeader(containing address: UInt64) -> UnsafeRawPointer? {
        var info = Dl_info()
        guard
            dladdr(UnsafeRawPointer(bitPattern: UInt(address)), &info) != 0,
            let path = info.dli_fname, let header = info.dli_fbase,
            CrashContext.isInsideApp(path: String(cString: path), appBundlePath: Bundle.main.bundlePath)
        else {
            return nil
        }
        return UnsafeRawPointer(header)
    }

    /// For a Swift class, the IMP is an "@objc thunk" without a source line. Its
    /// first branch into the same image (not to a stub like swift_retain) is the
    /// real method, which the backend can turn into file:line. arm64 only; on
    /// other CPUs, or when no such branch is found, nil (the thunk is used).
    private static func realMethod(calledBy thunk: UInt64, header: UnsafeRawPointer) -> UInt64? {
        #if arch(arm64)
        guard let code = UnsafePointer<UInt32>(bitPattern: UInt(thunk)) else { return nil }
        for index in 0..<32 {
            let instruction = code[index]
            if LeakDecision.isReturn(instruction) { return nil }
            let address = thunk + UInt64(index * 4)
            guard let target = LeakDecision.branchTarget(instruction: instruction, at: address),
                  target != thunk, appImageHeader(containing: target) == header, !isStub(target, header: header)
            else { continue }
            return target
        }
        #endif
        return nil
    }

    /// `true` for addresses in the image's stub sections (calls into other libraries).
    private static func isStub(_ address: UInt64, header: UnsafeRawPointer) -> Bool {
        let machHeader = header.assumingMemoryBound(to: mach_header_64.self)
        for section in ["__stubs", "__auth_stubs"] {
            var size: UInt = 0
            guard let start = getsectiondata(machHeader, "__TEXT", section, &size) else { continue }
            let base = UInt64(UInt(bitPattern: start))
            if address >= base && address < base + UInt64(size) { return true }
        }
        return false
    }
}

/// A weak reference, so the check itself never keeps a controller alive.
private final class WeakController {
    weak var value: UIViewController?
    init(_ value: UIViewController) { self.value = value }
}

// MARK: - Swizzles

// Why block-based IMPs with Unmanaged for the two inits: an init consumes `self`
// and returns a +1 object. Passing both through untouched keeps the memory
// rules exactly as the caller and the original implementation expect.
private typealias InitWithNibIMP = @convention(c) (
    Unmanaged<UIViewController>, Selector, NSString?, Bundle?
) -> Unmanaged<UIViewController>?
private typealias InitWithCoderIMP = @convention(c) (
    Unmanaged<UIViewController>, Selector, NSCoder
) -> Unmanaged<UIViewController>?

private func swizzleInitWithNibName() {
    let selector = #selector(UIViewController.init(nibName:bundle:))
    guard let method = class_getInstanceMethod(UIViewController.self, selector) else { return }
    let original = unsafeBitCast(method_getImplementation(method), to: InitWithNibIMP.self)
    let block: @convention(block) (Unmanaged<UIViewController>, NSString?, Bundle?) -> Unmanaged<UIViewController>? = {
        let result = original($0, selector, $1, $2)
        if let controller = result?.takeUnretainedValue() { LeakDetector.recordCreation(of: controller) }
        return result
    }
    method_setImplementation(method, imp_implementationWithBlock(block))
}

private func swizzleInitWithCoder() {
    let selector = #selector(UIViewController.init(coder:))
    guard let method = class_getInstanceMethod(UIViewController.self, selector) else { return }
    let original = unsafeBitCast(method_getImplementation(method), to: InitWithCoderIMP.self)
    let block: @convention(block) (Unmanaged<UIViewController>, NSCoder) -> Unmanaged<UIViewController>? = {
        let result = original($0, selector, $1)
        if let controller = result?.takeUnretainedValue() { LeakDetector.recordCreation(of: controller) }
        return result
    }
    method_setImplementation(method, imp_implementationWithBlock(block))
}

extension UIViewController {

    /// Swaps in `leak_viewDidDisappear` once (the guard is LeakDetector's static let).
    fileprivate static func swizzleLeakViewDidDisappear() {
        guard
            let original = class_getInstanceMethod(UIViewController.self, #selector(viewDidDisappear(_:))),
            let replacement = class_getInstanceMethod(UIViewController.self, #selector(leak_viewDidDisappear(_:)))
        else {
            return
        }
        method_exchangeImplementations(original, replacement)
    }

    // After the exchange, this name points to the original `viewDidDisappear`.
    @objc private func leak_viewDidDisappear(_ animated: Bool) {
        leak_viewDidDisappear(animated)
        LeakDetector.controllerDidDisappear(self)
    }
}
#endif
