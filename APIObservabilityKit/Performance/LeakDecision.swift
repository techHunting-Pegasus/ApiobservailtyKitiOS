//
//  LeakDecision.swift
//  APIObservabilityKit
//
//  The rules of leak detection, kept free of UIKit so they can be unit tested
//  on macOS. LeakDetector gathers the facts; this file decides.
//

import Foundation

/// Decides whether a closed screen leaked, and which method marks its class.
enum LeakDecision {

    /// A view controller that was closed (popped / dismissed) 3 s ago is leaked
    /// when it is still in memory but in no window, has no parent and is not
    /// presented: nothing on screen uses it, yet something still holds it.
    static func isLeaked(
        isAlive: Bool, hasWindow: Bool, hasParent: Bool, isPresented: Bool, alreadyReported: Bool
    ) -> Bool {
        isAlive && !hasWindow && !hasParent && !isPresented && !alreadyReported
    }

    /// Preference of a method as "where this class is written" (lower is better),
    /// or nil when the selector must not be used. Methods a screen class almost
    /// always defines come first, so the dashboard points at the class's own file.
    static func definitionRank(ofSelector name: String) -> Int? {
        switch name {
        case "viewDidLoad": return 0
        case "loadView": return 1
        case "viewWillAppear:": return 2
        case "viewDidAppear:": return 3
        case ".cxx_destruct": return 6 // Compiler generated: last resort.
        default:
            if name.hasPrefix("init") { return 4 }
            return name.hasPrefix(".") ? nil : 5
        }
    }

    /// Target of an arm64 `B` / `BL` instruction at `address`, or nil for any other
    /// instruction. Why: a Swift class's methods are reached from Objective-C
    /// through a compiler-generated "@objc thunk" that has no source line; the
    /// thunk's branch goes to the real method, which has the file and line.
    static func branchTarget(instruction: UInt32, at address: UInt64) -> UInt64? {
        let opcode = instruction >> 26
        guard opcode == 0b100101 || opcode == 0b000101 else { return nil } // BL or B
        // imm26 is a signed count of 4-byte instructions.
        let imm26 = Int64(instruction & 0x03FF_FFFF)
        let offset = (imm26 << 38) >> 36 // Sign-extend 26 bits, then * 4.
        return UInt64(bitPattern: Int64(bitPattern: address) &+ offset)
    }

    /// arm64 `RET` / `RETAB`: the end of a function.
    static func isReturn(_ instruction: UInt32) -> Bool {
        instruction == 0xD65F_03C0 || instruction == 0xD65F_0FFF
    }

    /// The best of `selectors` by `definitionRank`, or nil if none is usable.
    static func bestDefinitionSelector(_ selectors: [String]) -> String? {
        selectors
            .compactMap { name in definitionRank(ofSelector: name).map { (name, $0) } }
            .min { $0.1 < $1.1 }?
            .0
    }
}
