//
//  AnalyticsTests.swift
//
//  Pending events on disk, numbers JSON cannot hold, and no waiting on the main thread.
//  Run with scripts/test-analytics.sh (macOS, no Xcode project needed).
//

import Foundation

@main
enum AnalyticsTests {

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError(message) }
    }

    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("analytics-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }

        try testUnsupportedNumbers()
        testEventsSurviveRestart(folder.appendingPathComponent("restart/events.jsonl"))
        testStoreLimit(folder.appendingPathComponent("limit/events.jsonl"))
        try testCutOffLine(folder.appendingPathComponent("cut/events.jsonl"))
        try testImportFromOlderSDK(folder.appendingPathComponent("import/events.jsonl"))
        testDebugFlagDoesNotWait()
        print("PASS: analytics tests")
    }

    static func event(_ name: String, properties: [String: AnalyticsValue] = [:]) -> PendingAnalyticsEvent {
        PendingAnalyticsEvent(event: AnalyticsEvent(
            eventId: name, name: name, type: "custom", properties: properties, timestamp: "", sessionId: "",
            anonymousId: "", platform: "ios", appVersion: "", iosVersion: "", deviceModel: ""
        ), debug: false)
    }

    static func names(_ store: AnalyticsEventStore) -> [String] { store.events.map(\.event.name) }

    static func testUnsupportedNumbers() throws {
        let bad: [Any] = [Double.nan, Double.infinity, -Double.infinity, Float.nan, Float.infinity]
        for value in bad { check(AnalyticsValue(value) == nil, "\(value) must be refused") }
        check(AnalyticsValue(1.5) == .double(1.5) && AnalyticsValue(Float(0.5)) == .double(0.5), "Normal numbers must stay")
        check(AnalyticsValue(true) == .bool(true) && AnalyticsValue(3) == .int(3), "Bool or Int changed")
    }

    static func testEventsSurviveRestart(_ file: URL) {
        let store = AnalyticsEventStore(fileURL: file)
        for name in ["a", "b", "c"] { store.append(event(name, properties: ["text": .string("line\nbreak")])) }
        check(names(AnalyticsEventStore(fileURL: file)) == ["a", "b", "c"], "Events lost after a restart")
        store.remove(eventIds: ["b"])
        store.append(event("d"))
        check(names(AnalyticsEventStore(fileURL: file)) == ["a", "c", "d"], "Wrong events after an upload")
    }

    static func testStoreLimit(_ file: URL) {
        let store = AnalyticsEventStore(fileURL: file)
        for index in 0..<2_500 { store.append(event("\(index)")) }
        check((1_000...1_100).contains(store.events.count), "The store keeps \(store.events.count) events")
        check(names(store).last == "2499", "The newest event was dropped")
        check(names(AnalyticsEventStore(fileURL: file)) == names(store), "File and memory differ")
    }

    /// The app was killed in the middle of writing a line.
    static func testCutOffLine(_ file: URL) throws {
        AnalyticsEventStore(fileURL: file).append(event("whole"))
        var data = try Data(contentsOf: file)
        data.append(Data(#"{"event": {"eventId": "cu"#.utf8))
        try data.write(to: file)
        AnalyticsEventStore(fileURL: file).append(event("next"))
        check(names(AnalyticsEventStore(fileURL: file)) == ["whole", "next"], "A cut-off line damaged other events")
    }

    static func testImportFromOlderSDK(_ file: URL) throws {
        let oldFile = file.deletingPathExtension().appendingPathExtension("json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode([event("old1"), event("old2")]).write(to: oldFile)
        AnalyticsEventStore(fileURL: file).append(event("new"))
        check(names(AnalyticsEventStore(fileURL: file)) == ["old1", "old2", "new"], "Events of the older SDK were lost")
        check(!FileManager.default.fileExists(atPath: oldFile.path), "The old file must be removed")
    }

    /// Apps read this on the main thread, also while many events are being saved.
    static func testDebugFlagDoesNotWait() {
        APIAnalytics.shared.setDebugEnabled(false)
        for index in 0..<20_000 { APIAnalytics.shared.logEvent("busy", parameters: ["index": index]) }
        let start = Date()
        _ = APIAnalytics.shared.isDebugEnabled
        let waited = Date().timeIntervalSince(start)
        check(waited < 0.01, "isDebugEnabled waited \(waited) s")
    }
}
