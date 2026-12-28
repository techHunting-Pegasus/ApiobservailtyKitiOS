//
//  APILog.swift
//  APIObservabilityKit
//
//  Optional: logs with a level. `print` and `NSLog` are captured without any code,
//  but they have no level, and `os_log` / `Logger` cannot be captured at all.
//
//      APILog.error("Payment failed: \(reason)")
//

import Foundation

/// Prints a message and shows it in the dashboard's Realtime and Saved logs.
/// While the SDK is off it only prints.
public enum APILog {

    public static func debug(_ message: String) { log(.debug, message) }
    public static func info(_ message: String) { log(.info, message) }
    public static func warning(_ message: String) { log(.warning, message) }
    public static func error(_ message: String) { log(.error, message) }

    private static func log(_ level: UserLogLevel, _ message: String) {
        // Past the capture, otherwise the line would arrive twice.
        APIObservabilityLogger.write("[\(level.rawValue)] \(message)")
        UserLogs.shared.add(.app, level, message)
    }
}
