//
//  PlayerURLSanitizer.swift
//  APIObservabilityKit
//
//  Signed video URLs carry secrets in the query string (?token=, ?Signature=)
//  or as a path segment (a JWT or a long random key). Only the scheme, host and
//  a cleaned path ever leave the device. The backend repeats the same rules.
//

import Foundation

/// Makes a video URL safe to upload.
enum PlayerURLSanitizer {

    static let maxLength = 1000
    static let tokenPlaceholder = ":token"

    /// `scheme://host[:port]/path` with tokens replaced, `file:///name` for a local
    /// file (its folder can contain the user's name), or `unknown`.
    static func sanitize(_ url: URL?) -> String {
        guard let url, let scheme = url.scheme?.lowercased() else { return "unknown" }

        if scheme == "file" {
            return String("file:///\(url.lastPathComponent)".prefix(maxLength))
        }
        guard scheme == "http" || scheme == "https", let host = url.host else { return "unknown" }

        let port = url.port.map { ":\($0)" } ?? ""
        let path = url.path
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { looksLikeToken(String($0)) ? tokenPlaceholder : String($0) }
            .joined(separator: "/")
        return String("\(scheme)://\(host)\(port)\(path)".prefix(maxLength))
    }

    /// A JWT, or a long random-looking segment that is not a UUID or a file name.
    static func looksLikeToken(_ segment: String) -> Bool {
        if segment.hasPrefix("eyJ") { return true }
        if UUID(uuidString: segment) != nil { return false }
        guard segment.count >= 32 else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-~=+%"))
        return segment.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}
