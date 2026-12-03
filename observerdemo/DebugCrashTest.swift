//
//  DebugCrashTest.swift
//  observerdemo
//
//  DEBUG-only helpers to test crash reporting end to end:
//  - `-APIObsLocalE2E` launch argument: send analytics + crash reports to the backend
//    in APIObservability-Info.plist (git-ignored) instead of the normal endpoint.
//  - `-APIObsCrashTest` launch argument, or the "Crash test" button: crash on purpose.
//

#if DEBUG
import Foundation

enum DebugCrashTest {

    /// Analytics settings for the local backend, or nil when not requested / plist missing.
    static func localAnalyticsSettings() -> (apiKey: String, endpoint: URL)? {
        guard
            ProcessInfo.processInfo.arguments.contains("-APIObsLocalE2E"),
            let url = Bundle.main.url(forResource: "APIObservability-Info", withExtension: "plist"),
            let values = NSDictionary(contentsOf: url),
            let apiKey = values["API_KEY"] as? String,
            let baseURL = (values["BASE_URL"] as? String).flatMap(URL.init(string:))
        else {
            return nil
        }
        return (apiKey, baseURL.appendingPathComponent("api/v1/analytics/events"))
    }

    /// Crashes 3 s after launch when started with `-APIObsCrashTest`. The delay lets the
    /// SDK save this launch's crash context (loaded images) first, as in a real app.
    static func crashIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains("-APIObsCrashTest") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            crashNow()
        }
    }

    /// Force-unwraps nil: a real Swift crash with a known function and line.
    @inline(never)
    static func crashNow() {
        let missingValue: String? = nil
        print("Crash test: \(missingValue!.count)")
    }
}
#endif
