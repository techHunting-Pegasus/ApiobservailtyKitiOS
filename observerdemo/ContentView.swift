//
//  ContentView.swift
//  observerdemo
//
//  Created by Ishpreet singh on 06/10/26.
//

import SwiftUI
import APIObservabilityKit

struct ContentView: View {

    @State private var result = "No API call yet"
    @State private var isLoading = false
    @State private var showsPlayerTest = false

    var body: some View {
        VStack(spacing: 20) {

            Text("API Observability Test")
                .font(.title2)
                .fontWeight(.semibold)

            Button {
                testAPI()
            } label: {
                Text(isLoading ? "Loading..." : "Test API")
                    .frame(maxWidth: .infinity)
                    .padding()
            }
            .buttonStyle(.borderedProminent)
            .disabled(isLoading)

            Button("Log add_to_cart") {
                APIAnalytics.shared.logEvent("add_to_cart", parameters: ["sku": "A1", "price": 9.99])
            }
            .buttonStyle(.bordered)

            // Realtime logs test: the three lines show up in the dashboard within a few seconds.
            Button("Print test logs") {
                print("Test line from print")
                NSLog("Test line from NSLog")
                APILog.warning("Test line from APILog, token=must-be-hidden")
            }
            .buttonStyle(.bordered)

            // Player Observer test (see PlayerTestView.swift).
            Button("Player test") { showsPlayerTest = true }
                .buttonStyle(.bordered)

            #if DEBUG
            Button("Crash test", role: .destructive) {
                DebugCrashTest.crashNow()
            }
            .buttonStyle(.bordered)

            // Performance monitoring test (see DebugPerformanceTest.swift).
            HStack {
                Button("Leak a screen") { DebugPerformanceTest.leakAScreen() }
                Button("Burn CPU 5 s") { DebugPerformanceTest.burnCPUForFiveSeconds() }
            }
            .buttonStyle(.bordered)
            HStack {
                Button("Allocate 300 MB") { DebugPerformanceTest.allocate300Megabytes() }
                Button("Block main 3 s") { DebugPerformanceTest.blockMainThreadForThreeSeconds() }
            }
            .buttonStyle(.bordered)
            #endif

            ScrollView {
                Text(result)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .frame(maxHeight: 300)
        }
        .onAppear(perform: {
            #if DEBUG
            // Automated testing: `-APIObsTestAPI` presses "Test API" once at launch.
            if ProcessInfo.processInfo.arguments.contains("-APIObsTestAPI") {
                testAPI()
            }
            #endif
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: {
                APIAnalytics.shared.logEvent("kya_haal_h", parameters: ["skdfgefberbu": "ergqer1", "prdfgdefvice": 9.99])
                
                APIAnalytics.shared.logEvent("no", parameters: ["skdfg6978967efberbu": "ergqe6789r1", "prdf67896789gdefvice": 9.99])
                
                
                APIAnalytics.shared.logEvent("test1", parameters: ["werfer": "ergqtwetwetwer1", "prdfgertedefvice": 9.99])
                
            })
        })
        .padding()
        .sheet(isPresented: $showsPlayerTest) { PlayerTestView() }
        .trackScreen("Home")
    }

    private func testAPI() {

        guard let url = URL(
            string: "https://jsonplaceholder.typicode.com/posts/1"
        ) else {
            return
        }

        isLoading = true
        result = "Calling API..."

        URLSession.shared.dataTask(with: url) { data, response, error in

            DispatchQueue.main.async {
                isLoading = false
            }

            if let error {
                DispatchQueue.main.async {
                    result = "Error:\n\(error.localizedDescription)"
                }
                return
            }

            if let httpResponse = response as? HTTPURLResponse {
//                print("Status Code:", httpResponse.statusCode)
//                print("Headers:", httpResponse.allHeaderFields)
            }

            guard let data else {
                DispatchQueue.main.async {
                    result = "No response data"
                }
                return
            }

            let responseString =
                String(data: data, encoding: .utf8) ?? "Invalid response"

//            print("Response:")
//            print(responseString)

            DispatchQueue.main.async {
                result = responseString
            }
        }
        .resume()
    }
}

#Preview {
    ContentView()
}
