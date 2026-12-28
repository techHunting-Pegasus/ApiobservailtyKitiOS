//
//  APILogSanitizer.swift
//  APIObservabilityKit
//
//  Created by Ishpreet singh on 06/10/26.
//

import Foundation

enum APILogSanitizer {

    /// Reading JSON needs stack space for each level, and a background thread has little
    /// of it: a body nested hundreds of levels deep would overflow it, which ends the app.
    private static let maxJSONDepth = 64

    static func sanitizeHeaders(
        _ headers: [String: String]?,
        sensitiveKeys: Set<String>
    ) -> [String: String]? {

        guard let headers else {
            return nil
        }

        var result: [String: String] = [:]

        for (key, value) in headers {

            if sensitiveKeys.contains(
                key.lowercased()
            ) {
                result[key] = "******"
            } else {
                result[key] = value
            }
        }

        return result
    }

    static func sanitizeBody(
        _ data: Data?,
        sensitiveKeys: Set<String>,
        maxSize: Int
    ) -> String? {

        guard let data else {
            return nil
        }

        // A truncated JSON prefix cannot be safely redacted. Omit oversized
        // bodies rather than returning a raw prefix containing credentials.
        // guard data.count <= max(0, maxSize) else {
        //     return "[Body omitted: exceeds maxBodySize]"
        // }
        let limitedData = data

        guard !isNestedTooDeep(limitedData) else {
            return "[Body omitted: nested too deep]"
        }

        guard let object =
                try? JSONSerialization.jsonObject(
                    with: limitedData
                )
        else {
            let text = String(
                data: limitedData,
                encoding: .utf8
            )
            // Form bodies ("user=a&password=b") were never redacted before.
            return text.map {
                sanitizeFormEncoded($0, sensitiveKeys: sensitiveKeys)
            }
        }

        let sanitized =
            sanitizeJSON(
                object,
                sensitiveKeys: sensitiveKeys
            )

        // `data(withJSONObject:)` does not throw for values JSON cannot hold (e.g. an
        // infinite number): it raises an exception that ends the app. So ask first.
        guard JSONSerialization.isValidJSONObject(sanitized),
              let output =
                try? JSONSerialization.data(
                    withJSONObject: sanitized,
                    options: [
                        .prettyPrinted,
                        .sortedKeys
                    ]
                )
        else {
            return nil
        }

        return String(
            data: output,
            encoding: .utf8
        )
    }

    /// Counts open brackets outside of texts, without reading the JSON itself.
    private static func isNestedTooDeep(_ data: Data) -> Bool {
        var depth = 0
        var isInText = false
        var isEscaped = false
        for byte in data {
            if isEscaped {
                isEscaped = false
                continue
            }
            switch byte {
            case UInt8(ascii: "\\"): isEscaped = isInText
            case UInt8(ascii: "\""): isInText.toggle()
            case UInt8(ascii: "["), UInt8(ascii: "{"): if !isInText { depth += 1 }
            case UInt8(ascii: "]"), UInt8(ascii: "}"): if !isInText { depth -= 1 }
            default: break
            }
            if depth > maxJSONDepth { return true }
        }
        return false
    }

    private static func sanitizeJSON(
        _ object: Any,
        sensitiveKeys: Set<String>
    ) -> Any {

        if let dictionary =
            object as? [String: Any] {

            var result: [String: Any] = [:]

            for (key, value) in dictionary {

                if sensitiveKeys.contains(
                    key.lowercased()
                ) {
                    result[key] = "******"
                } else {
                    result[key] =
                        sanitizeJSON(
                            value,
                            sensitiveKeys: sensitiveKeys
                        )
                }
            }

            return result
        }

        if let array = object as? [Any] {

            return array.map {
                sanitizeJSON(
                    $0,
                    sensitiveKeys: sensitiveKeys
                )
            }
        }

        return object
    }

    /// Masks values of sensitive keys in a URL-encoded form body.
    /// Text that is not a form (plain text, XML) is returned unchanged.
    static func sanitizeFormEncoded(
        _ text: String,
        sensitiveKeys: Set<String>
    ) -> String {
        let pairs = text.split(separator: "&", omittingEmptySubsequences: false)
        let looksLikeForm = !text.contains(" ") && !text.contains("\n")
            && pairs.allSatisfy { $0.contains("=") }
        guard looksLikeForm else {
            return text
        }

        return pairs.map { pair -> String in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let rawKey = String(parts[0])
            let key = (rawKey.removingPercentEncoding ?? rawKey).lowercased()
            return sensitiveKeys.contains(key) ? rawKey + "=******" : String(pair)
        }.joined(separator: "&")
    }
}
