//
//  APIObservabilityLogger.swift
//  APIObservabilityKit
//

import Foundation

/// The SDK's only way to write to the console.
///
/// Why one place: every message obeys `logToConsole`, so a Release build can
/// switch all SDK output off with one flag instead of hunting `print` calls.
enum APIObservabilityLogger {

    /// Prints `message` when console logging is enabled for the running SDK.
    /// The message is built lazily, so nothing is formatted when logging is off.
    static func log(_ message: @autoclosure () -> String) {
        guard APIObservability.shared.configuration?.logToConsole ?? true else {
            return
        }
        write(message())
    }

    /// Writes to the console without the `logToConsole` check. Not `print`: the SDK
    /// captures prints as the app's logs, and its own messages must not be among them.
    static func write(_ message: String) {
        if !ConsoleCapture.shared.writeToConsole(message) {
            print(message)
        }
    }
}
