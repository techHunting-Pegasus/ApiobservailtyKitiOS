
import Foundation
import Network

final class APINetworkInfo {

    static let shared = APINetworkInfo()

    private let monitor = NWPathMonitor()

    private let queue = DispatchQueue(
        label: "com.apiobservability.network",
        qos: .utility
    )

    /// Written on `queue`, read by every finished API request on other threads.
    private let pathLock = NSLock()
    private var currentPath: NWPath? // Guarded by pathLock.

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let isFirstPath = self.pathLock.withLock { self.currentPath == nil }
            let previousType = isFirstPath ? nil : self.networkType
            self.pathLock.withLock { self.currentPath = path }
            if previousType != self.networkType {
                UserLogs.shared.add(.system, .info, "Network: \(self.networkType)")
            }
        }

        monitor.start(queue: queue)
    }

    var networkType: String {
        guard let path = pathLock.withLock({ currentPath }) else {
            return "Unknown"
        }

        guard path.status == .satisfied else {
            return "No Internet"
        }

        if path.usesInterfaceType(.wifi) {
            return "WiFi"
        }

        if path.usesInterfaceType(.cellular) {
            return "Cellular"
        }

        if path.usesInterfaceType(.wiredEthernet) {
            return "Ethernet"
        }

        return "Other"
    }
}

