import Foundation
import Combine

/// In-process state centre. The proxy writes, the UI reads.
/// All published changes are dispatched to the main queue so SwiftUI can bind directly.
/// No logs and no access history are kept, matching the Android app.
final class ProxyState: ObservableObject {
    static let shared = ProxyState()

    struct Snapshot {
        let running: Bool
        let port: Int
        let clients: Int
        let error: String?
    }

    @Published private(set) var running = false
    @Published private(set) var port = 0
    @Published private(set) var clients = 0
    @Published private(set) var error: String?

    private init() {}

    func setRunning(_ value: Bool, port portValue: Int? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.running = value
            if let p = portValue { self.port = p }
            if value { self.error = nil } else { self.clients = 0 }
        }
    }

    func updateClients(_ value: Int) {
        DispatchQueue.main.async { [weak self] in self?.clients = value }
    }

    func updateError(_ message: String?) {
        DispatchQueue.main.async { [weak self] in self?.error = message }
    }

    var snapshot: Snapshot {
        Snapshot(running: running, port: port, clients: clients, error: error)
    }
}
