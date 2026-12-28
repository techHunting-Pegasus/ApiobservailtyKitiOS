//
//  ConsoleCapture.swift
//  APIObservabilityKit
//
//  Reads what the app writes with `print` (stdout) and `NSLog` (stderr).
//
//      print("hi") ──▶ stdout ──▶ pipe ──▶ reader ──┬──▶ the real console (Xcode still shows it)
//                                                  └──▶ onLine("hi")
//
//  iOS has no API to read an app's own prints, so stdout and stderr are pointed
//  to a pipe with `dup2`, and everything read from it is passed on unchanged.
//  `os_log` and `Logger` do not use these streams: use `APILog` instead of them.
//
//  The SDK's own messages go to the real console directly (`writeToConsole`).
//  Otherwise "uploaded 5 log lines" would be a new log line to upload, forever.
//

import Foundation

/// Process-wide, because a process has only one stdout.
final class ConsoleCapture: @unchecked Sendable {

    static let shared = ConsoleCapture()

    /// One redirected stream.
    private struct Stream {
        let descriptor: Int32
        /// A copy of where the stream went before, i.e. the real console.
        let console: Int32
        let reader: DispatchSourceRead
    }

    /// The app's `print` waits when the pipe is full, so the reader must not be slow:
    /// a higher priority than the SDK's other queues, and no work besides passing lines on.
    private let queue = DispatchQueue(label: "com.apiobservability.console", qos: .userInitiated)
    private let lock = NSLock()
    private var streams: [Stream] = [] // Guarded by lock.

    private init() {}

    /// Starts reading. `onLine` is called on a background queue.
    func start(onLine: @escaping (String) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard streams.isEmpty else { return }
        streams = [STDOUT_FILENO, STDERR_FILENO].compactMap { redirect($0, onLine: onLine) }
        // A pipe makes stdout collect 4 KB before writing; per line, prints arrive at once.
        setvbuf(stdout, nil, _IOLBF, 0)
        isConsoleCaptureActive = !streams.isEmpty
    }

    /// Gives stdout and stderr back to the real console.
    func stop() {
        lock.lock()
        defer { lock.unlock() }
        isConsoleCaptureActive = false
        fflush(stdout)
        for stream in streams {
            // Closes the pipe's last writer: the reader gets the rest, then "end of file", and cleans up.
            dup2(stream.console, stream.descriptor)
        }
        streams = []
    }

    /// Writes one line to the real console only. False when nothing is captured: use `print` then.
    func writeToConsole(_ message: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let console = streams.first(where: { $0.descriptor == STDOUT_FILENO })?.console else { return false }
        Self.write(Data((message + "\n").utf8), to: console)
        return true
    }

    /// Points `descriptor` to a new pipe and reads the pipe. nil when the system has no free descriptors.
    private func redirect(_ descriptor: Int32, onLine: @escaping (String) -> Void) -> Stream? {
        let console = dup(descriptor)
        var ends: [Int32] = [-1, -1]
        guard console >= 0 else { return nil }
        guard pipe(&ends) == 0 else {
            close(console)
            return nil
        }
        let (readEnd, writeEnd) = (ends[0], ends[1])
        // A write to a closed pipe or console must fail quietly, not end the app with SIGPIPE.
        _ = fcntl(writeEnd, F_SETNOSIGPIPE, 1)
        _ = fcntl(console, F_SETNOSIGPIPE, 1)
        dup2(writeEnd, descriptor)
        close(writeEnd) // `descriptor` is now the pipe's only writer.

        let reader = DispatchSource.makeReadSource(fileDescriptor: readEnd, queue: queue)
        var splitter = LineSplitter()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        reader.setEventHandler {
            let count = read(readEnd, &buffer, buffer.count)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { return } // Called again when there is data.
            guard count > 0 else {
                reader.cancel()
                return
            }
            let data = Data(buffer.prefix(count))
            Self.write(data, to: console)
            splitter.append(data).forEach(onLine)
        }
        reader.setCancelHandler {
            close(readEnd)
            close(console)
        }
        reader.resume()
        return Stream(descriptor: descriptor, console: console, reader: reader)
    }

    /// `write` may take only a part of the data, so repeat until all of it is out.
    private static func write(_ data: Data, to descriptor: Int32) {
        data.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress! + written, bytes.count - written)
                guard count > 0 else { return } // The console is gone (e.g. Xcode detached).
                written += count
            }
        }
    }
}

/// Read by the crash handler, which cannot use objects or locks.
nonisolated(unsafe) var isConsoleCaptureActive = false
