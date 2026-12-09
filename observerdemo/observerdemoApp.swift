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
    init() {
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
                    // Production backend (Render). For a local backend use http://localhost:3001/... instead.
                    monitoringURL: URL(string: "https://api-observability-backend.onrender.com/api/v1/monitoring/logs"),
                    // Production key (backend on Render): switch back to use production.
                    apikey: "obs_7d8cab9c90d4f86989384f09fc1a333ef9db102a41a680058610c7099ec7695e",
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
                apiKey: "obs_7d8cab9c90d4f86989384f09fc1a333ef9db102a41a680058610c7099ec7695e",
                // Local backend project "multitv.observerdemo".
                // apiKey: "obs_bcbb13e57b33cf719caf40ffa21e743fd88c9bbd220dacb4002a8c0df2359dc6",
                // Production backend (Render): crashes, analytics and performance (same host as monitoringURL).
                endpoint: URL(string: "https://api-observability-backend.onrender.com/api/v1/analytics/events")!,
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
