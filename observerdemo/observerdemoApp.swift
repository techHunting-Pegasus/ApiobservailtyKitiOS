//
//  observerdemoApp.swift
//  observerdemo
//
//  Created by Ishpreet singh on 06/10/26.
//

import SwiftUI
import APIObservabilityKit

@main
struct observerdemoApp: App {

    /// Stands in for the check a real app makes per user (its server, remote config or a
    /// silent push). false = the SDK is never started, so nothing is captured or sent.
    static let isSDKEnabled = true

    init() {
        if Self.isSDKEnabled {
            Self.startSDK()
        }
    }

    private static func startSDK() {
        APIObservability.shared.start(
            configuration:
                APIObservabilityConfiguration(
                    enabled: true,
                    logRequestHeaders: true,
                    logRequestBody: true,
                    logResponseHeaders: true,
                    logResponseBody: true,
                    maxBodySize: 10_000_000,
                    interval: 10,
                    batchSize: 5,
//                    monitoringURL:
//                        URL(
//                            string:
//                            "https://api-observability-backend.onrender.com/api/v1/monitoring/logs"
//                        ),
////                    monitoringURL:
////                        URL(
////                            string:
////                            "http://10.0.1.43:3000/api/v1/monitoring/logs"
////                        ),
                    // Local backend (this Mac). Remove this line to send logs to production (Render).
//                    monitoringURL: URL(string: "http://10.0.1.130:3001/api/v1/monitoring/logs"),
                    // Production key (backend on Render): switch back to use production.
                    apikey: "obs_e35c2e027aee60948f8bd329613a454479be3c6d86aa3e0c78b4966ed800be7f",
                    // Local backend project "multitv.observerdemo" (http://10.0.1.130:3001).
                    // apikey: "obs_bcbb13e57b33cf719caf40ffa21e743fd88c9bbd220dacb4002a8c0df2359dc6",
                    appUserId: "usewf",
                    appUserEmail: "ew@gmail.com",
                    logintype:"guest",
                    deviceId:"wefvwrvr"
                    
                    
//                    ignoredHosts: [
//                        "your-api.com"
//                    ]
                )
        )

        var analyticsConfiguration = APIAnalyticsConfiguration(
                // Production key (backend on Render): switch back to use production.
                apiKey: "obs_e35c2e027aee60948f8bd329613a454479be3c6d86aa3e0c78b4966ed800be7f",
                // Local backend project "multitv.observerdemo".
                // apiKey: "obs_bcbb13e57b33cf719caf40ffa21e743fd88c9bbd220dacb4002a8c0df2359dc6",
//                endpoint: URL(string: "http://10.0.1.130:3001/api/v1/analytics/events")!,
                debug: false,
                debugDeviceName: "ishpreet iPhone",
                
            )
        #if DEBUG
        // Debug builds only: records which file:line allocated memory (memory hotspots).
        // It uses an undocumented iOS memory hook, so Release / App Store builds keep it off.
        analyticsConfiguration.performanceProfiling = true
        // Local end-to-end crash test (see DebugCrashTest.swift); normal runs are unchanged.
        if let local = DebugCrashTest.localAnalyticsSettings() {
            analyticsConfiguration.apiKey = local.apiKey
            analyticsConfiguration.endpoint = local.endpoint
        }
        #endif
        APIAnalytics.shared.start(configuration: analyticsConfiguration)
        #if DEBUG
        DebugCrashTest.crashIfRequested()
        DebugPerformanceTest.runAllIfRequested()
        #endif
    }
    
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
