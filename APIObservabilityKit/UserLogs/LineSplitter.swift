//
//  LineSplitter.swift
//  APIObservabilityKit
//

import Foundation

/// Cuts the raw bytes of stdout/stderr into lines. A line may arrive in several pieces.
struct LineSplitter {

    /// Longer lines are cut: the rest is skipped up to the next line break.
    static let maxLineBytes = 32 * 1024

    private var partialLine = Data()

    /// Returns the lines completed by `data`, without empty ones.
    mutating func append(_ data: Data) -> [String] {
        let newline = UInt8(ascii: "\n")
        var lines: [String] = []
        var rest = data[...]
        while let end = rest.firstIndex(of: newline) {
            addToPartialLine(rest[..<end])
            let line = String(decoding: partialLine, as: UTF8.self)
            if !line.trimmingCharacters(in: .whitespaces).isEmpty { lines.append(line) }
            partialLine.removeAll(keepingCapacity: true)
            rest = rest[(end + 1)...]
        }
        addToPartialLine(rest)
        return lines
    }

    private mutating func addToPartialLine(_ bytes: Data) {
        partialLine.append(bytes.prefix(Self.maxLineBytes - partialLine.count))
    }
}
