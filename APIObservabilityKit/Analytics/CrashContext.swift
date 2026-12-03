//
//  CrashContext.swift
//  APIObservabilityKit
//
//  What the backend needs, besides the stack addresses, to turn a crash into
//  readable `function (file:line)` frames: which binaries were loaded and where.
//
//  Why it is saved every launch: a crash is reported on the NEXT launch, but the
//  load addresses change every launch (ASLR). So each launch saves its own context
//  and the next launch sends the saved one together with the crash marker.
//

import Foundation
import MachO

/// App, device and loaded-binary details of one launch.
struct CrashContext: Codable, Equatable {

    /// One binary loaded in the process (the app, a framework, a system library).
    struct BinaryImage: Codable, Equatable {
        /// File name, e.g. `MyApp` or `UIKitCore`.
        let name: String
        /// `LC_UUID`, uppercase with dashes: the key the backend finds the dSYM by.
        let uuid: String
        /// Where the image's Mach-O header is in memory, e.g. `0x104a00000`.
        let loadAddress: String
        /// `__TEXT` segment size, hex: the address range of the image's code.
        let size: String
        /// `true` for the app and the frameworks inside its bundle (we have their dSYMs).
        let isApp: Bool
    }

    let appVersion: String
    let buildNumber: String
    let osVersion: String
    let deviceModel: String
    let binaryImages: [BinaryImage]

    /// File next to the crash marker.
    static func fileURL(in directory: URL) -> URL {
        directory.appendingPathComponent("crash-context.json")
    }

    // MARK: - Capture

    /// The running launch's context. Walks every loaded image, so call it off the main thread.
    static func current() -> CrashContext {
        let info = Bundle.main.infoDictionary
        return CrashContext(
            appVersion: info?["CFBundleShortVersionString"] as? String ?? "Unknown",
            buildNumber: info?["CFBundleVersion"] as? String ?? "Unknown",
            osVersion: operatingSystemVersion(),
            deviceModel: machineIdentifier(),
            binaryImages: loadedBinaryImages(appBundlePath: Bundle.main.bundlePath)
        )
    }

    /// Every image dyld has loaded right now. Images without a UUID are left out:
    /// the backend could not match them to a dSYM anyway.
    static func loadedBinaryImages(appBundlePath: String) -> [BinaryImage] {
        var images: [BinaryImage] = []
        for index in 0..<_dyld_image_count() {
            guard
                let header = _dyld_get_image_header(index),
                let cPath = _dyld_get_image_name(index),
                let image = binaryImage(header: header, path: String(cString: cPath), appBundlePath: appBundlePath)
            else {
                continue
            }
            images.append(image)
        }
        return images
    }

    /// Reads `LC_UUID` and the `__TEXT` size from the image's load commands.
    /// Only 64-bit images exist on supported devices; anything else returns nil.
    static func binaryImage(
        header: UnsafePointer<mach_header>, path: String, appBundlePath: String
    ) -> BinaryImage? {
        guard header.pointee.magic == MH_MAGIC_64 else { return nil }

        var uuid: String?
        var textSize: UInt64 = 0
        // Load commands start right after the 64-bit header, one after another.
        var command = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.pointee.ncmds {
            let load = command.assumingMemoryBound(to: load_command.self).pointee
            if load.cmd == LC_UUID {
                let uuidCommand = command.assumingMemoryBound(to: uuid_command.self).pointee
                uuid = UUID(uuid: uuidCommand.uuid).uuidString
            } else if load.cmd == LC_SEGMENT_64 {
                let segment = command.assumingMemoryBound(to: segment_command_64.self).pointee
                if segmentName(segment) == "__TEXT" {
                    textSize = segment.vmsize
                }
            }
            command = command.advanced(by: Int(load.cmdsize))
        }

        guard let uuid else { return nil }
        return BinaryImage(
            name: (path as NSString).lastPathComponent,
            uuid: uuid,
            loadAddress: hex(UInt64(UInt(bitPattern: header))),
            size: hex(textSize),
            isApp: isInsideApp(path: path, appBundlePath: appBundlePath)
        )
    }

    /// `true` for the app binary and frameworks inside its bundle.
    /// `/var` is a link to `/private/var`, and dyld and Bundle do not always use the
    /// same spelling, so both are compared without the `/private` prefix.
    static func isInsideApp(path: String, appBundlePath: String) -> Bool {
        guard !appBundlePath.isEmpty else { return false }
        // standardizingPath also turns "a//b" into "a/b" (seen with $TMPDIR paths).
        let bundle = (appBundlePath as NSString).standardizingPath
        return withoutPrivatePrefix(path).hasPrefix(withoutPrivatePrefix(bundle) + "/")
    }

    private static func withoutPrivatePrefix(_ path: String) -> String {
        path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
    }

    // MARK: - Save / load

    /// Saves the context; a failure is logged and ignored (the crash is still counted).
    func save(to url: URL) {
        do {
            try JSONEncoder().encode(self).write(to: url, options: .atomic)
        } catch {
            APIObservabilityLogger.log("APIAnalytics: could not save crash context: \(error.localizedDescription)")
        }
    }

    /// The context a previous launch saved, or nil if there is none (or it is unreadable).
    static func load(from url: URL) -> CrashContext? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CrashContext.self, from: data)
    }

    // MARK: - Helpers

    /// `0x` + lowercase hex, the address format the backend expects.
    static func hex(_ value: UInt64) -> String {
        "0x" + String(value, radix: 16)
    }

    /// Segment names are a fixed 16-byte C array, not always zero-terminated.
    private static func segmentName(_ segment: segment_command_64) -> String {
        withUnsafeBytes(of: segment.segname) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// e.g. "18.1" or "18.1.1". Read from ProcessInfo so no UIKit is needed.
    private static func operatingSystemVersion() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let base = "\(version.majorVersion).\(version.minorVersion)"
        return version.patchVersion > 0 ? "\(base).\(version.patchVersion)" : base
    }

    /// Hardware model, e.g. `iPhone16,1`.
    private static func machineIdentifier() -> String {
        // In the Simulator `uname` says only "arm64"; the simulated model is in the env.
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return simulated
        }
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafeBytes(of: systemInfo.machine) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
