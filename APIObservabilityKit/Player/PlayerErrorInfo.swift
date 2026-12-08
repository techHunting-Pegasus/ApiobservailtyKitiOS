//
//  PlayerErrorInfo.swift
//  APIObservabilityKit
//
//  AVPlayer often reports a vague error ("The operation could not be completed",
//  AVFoundationErrorDomain -11800) while the real cause is in the underlying error
//  or in the item's error log ("HTTP 404: File Not Found"). This collects all three
//  so the dashboard can explain the error in plain words.
//

import Foundation
#if canImport(AVFoundation)
import AVFoundation
#endif

/// Builds `PlayerErrorPayload` values. Pure functions, so they are unit tested.
enum PlayerErrorInfo {

    /// The last entry of an item's error log, as plain values.
    struct LogEntry: Equatable {
        var domain: String?
        var statusCode: Int
        var comment: String?
        var uri: String?
    }

    /// Combines the player's error and the last error-log entry. Nil when both are missing.
    static func make(error: Error?, logEntry: LogEntry?) -> PlayerErrorPayload? {
        guard error != nil || logEntry != nil else { return nil }

        var payload = PlayerErrorPayload()
        if let error {
            let nsError = error as NSError
            payload.domain = nsError.domain
            payload.code = nsError.code
            payload.message = trimmed(nsError.localizedDescription, 500)
            if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
                payload.underlyingDomain = underlying.domain
                payload.underlyingCode = underlying.code
                payload.underlyingMessage = trimmed(underlying.localizedDescription, 500)
            }
        }
        if let logEntry {
            // A log entry alone (no NSError) still tells what failed.
            if payload.domain == nil { payload.domain = logEntry.domain }
            if payload.code == nil { payload.code = logEntry.statusCode }
            payload.httpStatus = httpStatus(statusCode: logEntry.statusCode, comment: logEntry.comment)
            payload.comment = logEntry.comment.flatMap { trimmed($0, 300) }
            payload.uri = logEntry.uri.map { PlayerURLSanitizer.sanitize(URL(string: $0)) }
        }
        return payload
    }

    /// The HTTP status: the log's status code when it is one (100-599), else
    /// "HTTP 404" read from the comment (CoreMedia puts its own code in statusCode).
    static func httpStatus(statusCode: Int, comment: String?) -> Int? {
        if (100...599).contains(statusCode) { return statusCode }
        guard let comment, let range = comment.range(of: #"HTTP (\d{3})"#, options: .regularExpression) else {
            return nil
        }
        let digits = comment[range].dropFirst(5)
        guard let status = Int(digits), (100...599).contains(status) else { return nil }
        return status
    }

    private static func trimmed(_ text: String, _ maxLength: Int) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : String(value.prefix(maxLength))
    }

    #if canImport(AVFoundation)
    /// The newest entry of the item's error log. Main-thread-free: AVFoundation allows any thread.
    static func lastLogEntry(of item: AVPlayerItem) -> LogEntry? {
        guard let event = item.errorLog()?.events.last else { return nil }
        return LogEntry(domain: event.errorDomain, statusCode: event.errorStatusCode,
                        comment: event.errorComment, uri: event.uri)
    }
    #endif
}
