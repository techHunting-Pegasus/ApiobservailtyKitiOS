//
//  LogMasker.swift
//  APIObservabilityKit
//
//  Hides passwords and tokens in log text before it is saved or uploaded.
//  Apps print anything, so this works on patterns, not on known fields:
//
//      token=abc123                      -> token=******
//      "password": "secret 1"            -> "password": ******
//      Authorization: Bearer eyJhbG...   -> Authorization: ******
//
//  It is a safety net, not a guarantee: apps should still not print secrets.
//

import Foundation

enum LogMasker {

    private static let stars = "******"

    /// Pattern and replacement, applied in this order.
    private static let rules: [(regex: NSRegularExpression, template: String)] = [
        // Header lines: a cookie or authorization value can hold spaces, so hide up to the closing quote or line end.
        rule(#"((?:set-)?cookie|authorization)("?\s*[:=]\s*)("(?:[^"\\]|\\.)*"|.*)"#, "$1$2\(stars)"),
        // key=value and "key": "value", also when the word is only a part of the key (accessToken, user_password).
        // No pattern for the part before the word: it would make long lines slow to search.
        rule(#"((?:password|passwd|secret|token|api[_-]?key|\botp|\bcvv)[\w-]*)("?\s*[:=]\s*)("(?:[^"\\]|\\.)*"|[^\s,;&})\]]+)"#, "$1$2\(stars)"),
        rule(#"\bbearer\s+[\w.~+/=-]{8,}"#, "Bearer \(stars)"),
        // JSON Web Tokens, wherever they are.
        rule(#"\beyJ[\w-]+\.[\w-]+\.[\w-]*"#, stars),
    ].compactMap { $0 }

    static func mask(_ text: String) -> String {
        var result = text
        for rule in rules {
            let range = NSRange(result.startIndex..., in: result)
            result = rule.regex.stringByReplacingMatches(in: result, range: range, withTemplate: rule.template)
        }
        return result
    }

    private static func rule(_ pattern: String, _ template: String) -> (regex: NSRegularExpression, template: String)? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        return (regex, template)
    }
}
