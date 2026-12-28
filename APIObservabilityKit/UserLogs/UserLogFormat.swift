//
//  UserLogFormat.swift
//  APIObservabilityKit
//
//  Turns what the SDK already collects into one readable log line each. The full
//  record (headers, stack, playback timeline) stays in its own dashboard tab.
//

import Foundation

enum UserLogFormat {

    struct Line: Equatable {
        let type: UserLogType
        let level: UserLogLevel
        let message: String
    }

    /// Events the SDK sends on its own; the other names come from the app.
    private static let automaticEvents: Set<String> = [
        "first_open", "app_update", "app_open", "app_background", "session_start", "session_end",
        "screen_duration", "user_engagement",
    ]

    /// `add_to_cart {price: 9.99, sku: "A1"}`
    static func event(_ name: String, properties: [String: AnalyticsValue]) -> Line {
        let details = properties.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", ")
        let text = details.isEmpty ? name : "\(name) {\(details)}"
        switch name {
        case "screen_view":
            return Line(type: .screen, level: .info, message: text)
        case "app_crash":
            return Line(type: .crash, level: .error, message: "The app crashed in its last run: \(text)")
        case "app_error":
            return Line(type: .app, level: .error, message: text)
        default:
            return Line(type: automaticEvents.contains(name) ? .system : .app, level: .info, message: text)
        }
    }

    /// `GET https://api.example.com/cart -> 200 (123 ms)`
    static func request(method: String, url: String, status: Int?, error: String?, durationMs: Int) -> Line {
        let result = status.map(String.init) ?? "no response"
        let reason = error.map { ": \($0)" } ?? ""
        let failed = error != nil || (status ?? 0) >= 400 || status == nil
        return Line(
            type: .api, level: failed ? .error : .info,
            message: "\(method) \(url) -> \(result) (\(durationMs) ms)\(reason)"
        )
    }

    /// `Memory spike`-style findings: `performance hang, value 3200.0, screen Home`
    static func performance(kind: String, value: Double?, className: String?) -> Line {
        let parts = [kind, className, value.map { "value \($0)" }].compactMap { $0 }
        return Line(type: .performance, level: .warning, message: parts.joined(separator: ", "))
    }
}

extension UserLogs {
    func add(_ line: UserLogFormat.Line, refId: String? = nil, at date: Date = Date()) {
        add(line.type, line.level, line.message, refId: refId, at: date)
    }
}
