//
//  AnalyticsCrashReporter.swift
//  APIObservabilityKit
//
//  Detects crashes of the host app so `app_crash` can be reported on the next launch.
//
//  When the app crashes nothing can be uploaded, so the handlers only write a tiny
//  marker file. The next launch reads it, deletes it and logs `app_crash`.
//
//  Marker format (one value per line). The first lines never change, so older
//  readers still work; the stack addresses were added after them:
//      signal\n<number>\n0x<pc>\n0x<caller>\n...
//      exception\n<name>\n<reason>\n0x<address>\n...
//
//  Safety rules:
//  - Handlers never throw and never touch the SDK's queue or objects.
//  - The signal handler only calls async-signal-safe functions (open, write, close,
//    sigaction, raise), and the marker path is allocated before any crash can happen.
//  - Any handler that was installed before ours (Crashlytics, Sentry, ...) is kept
//    and called afterwards, so we never hide a crash from another tool.
//

import Foundation

enum AnalyticsCrashReporter {

    /// What the previous run left behind.
    struct Report {
        /// Properties of the `app_crash` analytics event.
        let properties: [String: AnalyticsValue]
        /// Stack addresses, crashing frame first. Empty for markers of older SDK versions.
        var frames: [UInt64] = []
        /// When the crash happened: the marker file's modification date.
        var occurredAt: Date = Date()
    }

    /// Most stack addresses written per crash (the backend accepts 128).
    static let maxFrames = 128

    // MARK: - Install

    /// Installs the handlers once. Calling it again only turns recording back on after `disable`.
    static func install(markerURL: URL) {
        // The path must exist as a C string before any crash: no allocation in a handler.
        if crashMarkerPath == nil { crashMarkerPath = strdup(markerURL.path) }
        guard !installed else { return }
        installed = true

        prepareSignalHandlerBuffers()
        prepareSignalStack()

        previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            analyticsRecordException(exception)
            previousExceptionHandler?(exception)
        }

        for (index, signalNumber) in handledSignals.enumerated() {
            var action = sigaction()
            action.__sigaction_u.__sa_sigaction = analyticsSignalHandler
            // ONSTACK: run on the stack from `prepareSignalStack`, if the thread has one.
            action.sa_flags = SA_SIGINFO | SA_ONSTACK
            sigemptyset(&action.sa_mask)
            if sigaction(signalNumber, &action, previousActions + index) != 0 {
                // Could not install: make the saved "previous" action the default one.
                (previousActions + index).initialize(to: sigaction())
            }
        }
    }

    /// Stops recording crashes. The handlers stay installed and pass crashes on: taking them
    /// out could remove handlers another crash reporter added after ours.
    static func disable() {
        // Not freed: a handler may be reading it at this moment.
        crashMarkerPath = nil
    }

    // MARK: - Read on next launch

    /// Returns the crash left by the previous run, if any, and deletes the marker.
    static func takePendingReport(markerURL: URL) -> Report? {
        guard let data = try? Data(contentsOf: markerURL) else { return nil }
        // Read before deleting: the file's date is the crash time.
        let attributes = try? FileManager.default.attributesOfItem(atPath: markerURL.path)
        let occurredAt = attributes?[.modificationDate] as? Date ?? Date()
        try? FileManager.default.removeItem(at: markerURL)

        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let kind = lines.first else { return nil }

        var properties: [String: AnalyticsValue] = [:]
        // Index of the first stack address line: after the fixed header lines.
        let firstFrameLine: Int
        switch kind {
        case "signal":
            firstFrameLine = 2
            let number = lines.count > 1 ? Int32(lines[1]) ?? 0 : 0
            properties["crash_type"] = .string("signal")
            properties["signal"] = .string(signalName(number))
            properties["signal_number"] = .int(Int(number))
        case "exception":
            firstFrameLine = 3
            properties["crash_type"] = .string("exception")
            if lines.count > 1 { properties["exception_name"] = .string(String(lines[1].prefix(100))) }
            if lines.count > 2 { properties["exception_reason"] = .string(String(lines[2].prefix(200))) }
        default:
            return nil
        }
        let frames = parseFrames(Array(lines.dropFirst(firstFrameLine)))
        return Report(properties: properties, frames: frames, occurredAt: occurredAt)
    }

    /// `0x...` lines to addresses. A broken line (e.g. cut off by the crash) is skipped.
    static func parseFrames(_ lines: [String]) -> [UInt64] {
        var frames: [UInt64] = []
        for line in lines where line.hasPrefix("0x") {
            if let address = UInt64(line.dropFirst(2), radix: 16) {
                frames.append(address)
            }
        }
        return Array(frames.prefix(maxFrames))
    }

    static func markerURL(in directory: URL) -> URL {
        directory.appendingPathComponent("analytics-crash.marker")
    }

    /// Readable name of a signal number, e.g. 11 -> "SIGSEGV".
    static func signalName(_ number: Int32) -> String {
        switch number {
        case SIGABRT: return "SIGABRT"
        case SIGSEGV: return "SIGSEGV"
        case SIGBUS: return "SIGBUS"
        case SIGILL: return "SIGILL"
        case SIGFPE: return "SIGFPE"
        case SIGTRAP: return "SIGTRAP"
        default: return "SIG\(number)"
        }
    }

    // MARK: - State shared with the C handlers

    fileprivate static let handledSignals: [Int32] = [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP]

    // Allocated once, never freed: a handler must not allocate.
    fileprivate static let previousActions: UnsafeMutablePointer<sigaction> = {
        let pointer = UnsafeMutablePointer<sigaction>.allocate(capacity: handledSignals.count)
        pointer.initialize(repeating: sigaction(), count: handledSignals.count)
        return pointer
    }()

    nonisolated(unsafe) fileprivate static var installed = false
}

// Global state read by the handlers (they cannot capture anything).
nonisolated(unsafe) private var crashMarkerPath: UnsafeMutablePointer<CChar>?
nonisolated(unsafe) private var previousExceptionHandler: NSUncaughtExceptionHandler?

// Preallocated for the signal handler, which must not allocate (see `install`).
nonisolated(unsafe) private var backtraceBuffer: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
nonisolated(unsafe) private var hexLineBuffer: UnsafeMutablePointer<UInt8>?
/// "0x" + 16 hex digits + "\n".
private let hexLineCapacity = 19

/// Allocates the signal handler's buffers once, before any crash can happen.
private func prepareSignalHandlerBuffers() {
    let capacity = AnalyticsCrashReporter.maxFrames
    let frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: capacity)
    frames.initialize(repeating: nil, count: capacity)
    backtraceBuffer = frames
    hexLineBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: hexLineCapacity)
    // The first `backtrace` call loads and sets up the unwinder (it may allocate).
    // Doing it now means the call inside the signal handler does not.
    _ = backtrace(frames, Int32(capacity))
}

/// Endless recursion fills the thread's stack, so the handler has no room to run and the crash
/// is not recorded. This gives it a stack of its own. iOS sets one per thread, so only the
/// calling thread is covered: `install` runs on the main thread, where most app code runs.
private func prepareSignalStack() {
    var current = stack_t()
    // Another crash reporter may have set one: keep it.
    guard sigaltstack(nil, &current) == 0, current.ss_flags & SS_DISABLE != 0 else { return }
    let size = Int(SIGSTKSZ)
    var stack = stack_t()
    // Never freed: a crash can happen at any time.
    stack.ss_sp = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
    stack.ss_size = numericCast(size)
    sigaltstack(&stack, nil)
}

private func analyticsRecordException(_ exception: NSException) {
    guard let path = crashMarkerPath else { return }
    let name = exception.name.rawValue.replacingOccurrences(of: "\n", with: " ")
    let reason = (exception.reason ?? "").replacingOccurrences(of: "\n", with: " ")
    var text = "exception\n\(name.prefix(100))\n\(reason.prefix(200))\n"
    // Normal Swift is allowed here: an uncaught exception is not a signal yet.
    for address in exception.callStackReturnAddresses.prefix(AnalyticsCrashReporter.maxFrames) {
        text += "0x\(String(address.uint64Value, radix: 16))\n"
    }
    try? text.write(toFile: String(cString: path), atomically: false, encoding: .utf8)
}

private func analyticsSignalHandler(
    _ signalNumber: Int32,
    _ info: UnsafeMutablePointer<__siginfo>?,
    _ context: UnsafeMutableRawPointer?
) {
    // Only async-signal-safe calls from here on.
    if let path = crashMarkerPath {
        // O_EXCL: an uncaught exception ends in SIGABRT; keep the more detailed exception record.
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        if fd >= 0 {
            switch signalNumber {
            case SIGABRT: _ = write(fd, "signal\n6\n", 9)
            case SIGSEGV: _ = write(fd, "signal\n11\n", 10)
            case SIGBUS: _ = write(fd, "signal\n10\n", 10)
            case SIGILL: _ = write(fd, "signal\n4\n", 9)
            case SIGFPE: _ = write(fd, "signal\n8\n", 9)
            case SIGTRAP: _ = write(fd, "signal\n5\n", 9)
            default: _ = write(fd, "signal\n0\n", 9)
            }
            writeStackAddresses(fd, context: context)
            close(fd)
        }
    }

    // Let the console reader (another thread) save the app's last prints: they often say why it crashed.
    if isConsoleCaptureActive { usleep(100_000) }

    // Hand the crash on: restore whatever was installed before us (the default action
    // if nothing was) and raise the signal again.
    // Fallback first, so a missing entry below can never loop back into this handler.
    signal(signalNumber, SIG_DFL)
    for (index, handled) in AnalyticsCrashReporter.handledSignals.enumerated() where handled == signalNumber {
        var previous = (AnalyticsCrashReporter.previousActions + index).pointee
        sigaction(signalNumber, &previous, nil)
        break
    }
    raise(signalNumber)
}

// MARK: - Stack capture inside the signal handler (async-signal-safe only)

/// Writes the crashing PC, then the callers from `backtrace`, one `0x...` line each.
private func writeStackAddresses(_ fd: Int32, context: UnsafeMutableRawPointer?) {
    let pc = crashingProgramCounter(context)
    var written = 0
    if pc != 0 {
        writeHexLine(fd, pc)
        written = 1
    }

    guard let frames = backtraceBuffer else { return }
    let count = Int(backtrace(frames, Int32(AnalyticsCrashReporter.maxFrames)))
    var index = firstCallerIndex(frames, count: count, pc: pc, callerReturn: interruptedCallerAddress(context))
    while index < count && written < AnalyticsCrashReporter.maxFrames {
        let address = UInt64(UInt(bitPattern: frames[index]))
        if address != 0 {
            writeHexLine(fd, address)
            written += 1
        }
        index += 1
    }
}

/// `backtrace` starts inside this handler (2-4 frames, depending on optimization)
/// and `_sigtramp`. Those frames are not part of the crash. Where the crash really
/// continues, in order of reliability:
/// 1. the entry equal to the crashed function's return address (its caller),
/// 2. right after the entry equal to the PC,
/// 3. otherwise skip the first 2 entries.
private func firstCallerIndex(
    _ frames: UnsafeMutablePointer<UnsafeMutableRawPointer?>, count: Int, pc: UInt64, callerReturn: UInt64
) -> Int {
    if callerReturn != 0, let index = indexOf(callerReturn, in: frames, count: count) {
        return index
    }
    if pc != 0, let index = indexOf(pc, in: frames, count: count) {
        return index + 1
    }
    return min(2, count)
}

private func indexOf(
    _ address: UInt64, in frames: UnsafeMutablePointer<UnsafeMutableRawPointer?>, count: Int
) -> Int? {
    var index = 0
    while index < count {
        if UInt64(UInt(bitPattern: frames[index])) == address {
            return index
        }
        index += 1
    }
    return nil
}

/// The return address saved in the crashed function's frame record (`[fp + 8]`):
/// the same value `backtrace` lists for the crashed function's caller.
/// The frame pointer is only read when it lies inside this thread's stack, so a
/// corrupted register can never make the handler itself crash. 0 if unknown.
private func interruptedCallerAddress(_ context: UnsafeMutableRawPointer?) -> UInt64 {
    guard let context else { return 0 }
    let userContext = context.assumingMemoryBound(to: ucontext_t.self)
    guard let machineContext = userContext.pointee.uc_mcontext else { return 0 }
    #if arch(arm64)
    let framePointer = machineContext.pointee.__ss.__fp
    #elseif arch(x86_64)
    let framePointer = machineContext.pointee.__ss.__rbp
    #else
    let framePointer: UInt64 = 0
    #endif

    let thread = pthread_self()
    let stackTop = UInt64(UInt(bitPattern: pthread_get_stackaddr_np(thread)))
    let stackSize = UInt64(pthread_get_stacksize_np(thread))
    guard
        framePointer != 0, framePointer % 8 == 0, stackSize < stackTop,
        framePointer >= stackTop - stackSize, framePointer + 16 <= stackTop,
        let record = UnsafePointer<UInt64>(bitPattern: UInt(framePointer + 8))
    else {
        return 0
    }
    return record.pointee
}

/// The instruction that crashed, from the signal's machine context. 0 if unknown.
private func crashingProgramCounter(_ context: UnsafeMutableRawPointer?) -> UInt64 {
    guard let context else { return 0 }
    let userContext = context.assumingMemoryBound(to: ucontext_t.self)
    guard let machineContext = userContext.pointee.uc_mcontext else { return 0 }
    #if arch(arm64)
    return machineContext.pointee.__ss.__pc
    #elseif arch(x86_64)
    return machineContext.pointee.__ss.__rip
    #else
    return 0
    #endif
}

/// Writes `0x<hex>\n` with a hand-written formatter into the preallocated buffer:
/// `String(value, radix:)` would allocate, which is not allowed in a signal handler.
private func writeHexLine(_ fd: Int32, _ value: UInt64) {
    guard let line = hexLineBuffer else { return }
    line[0] = 0x30 // "0"
    line[1] = 0x78 // "x"
    var length = 2
    var shift: UInt64 = 60
    var started = false
    while true {
        let nibble = UInt8((value >> shift) & 0xF)
        // Leading zeros are left out, but a value of 0 still prints one digit.
        if nibble != 0 || started || shift == 0 {
            started = true
            line[length] = nibble < 10 ? 0x30 + nibble : 0x57 + nibble // "0"-"9", "a"-"f"
            length += 1
        }
        if shift == 0 { break }
        shift -= 4
    }
    line[length] = 0x0A // "\n"
    _ = write(fd, line, length + 1)
}
